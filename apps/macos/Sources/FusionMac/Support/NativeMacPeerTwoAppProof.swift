#if DEBUG && !FUSION_RELEASE_BUILD
import AppKit
import Darwin
import Foundation
import FusionCore
import Observation
import SwiftUI

/// Launched only by FusionMacEntry's exact Debug switch, before the normal app
/// constructs any account, model, device, or update service.
@MainActor struct NativeMacPeerTwoAppProofApp: App {
    struct Configuration {
        enum Role: String { case host, join }
        let role: Role
        let root: URL

        init?(arguments: [String]) {
            guard arguments.count == 2, let role = Role(rawValue: arguments[0]),
                  arguments[1].hasPrefix("/"),
                  let resolved = realpath(arguments[1], nil) else { return nil }
            defer { free(resolved) }
            let root = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
            var info = stat()
            guard lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == getuid(), info.st_mode & 0o777 == 0o700 else { return nil }
            self.role = role
            self.root = root
        }

        enum WorkspaceRoute: String { case web, direct }

        var workspaceRoute: WorkspaceRoute? {
            let environment = ProcessInfo.processInfo.environment
            guard environment["FUSION_MAC_LINK_WORKSPACE_ROLE"] == role.rawValue,
                  environment["FUSION_MAC_LINK_WORKSPACE_ROOT"] == root.path,
                  let route = environment["FUSION_MAC_LINK_WORKSPACE_ROUTE"] else { return nil }
            return WorkspaceRoute(rawValue: route)
        }

        var name: String { role == .host ? "Cedar Mac" : "Juniper Mac" }
        var peerName: String { role == .host ? "Juniper Mac" : "Cedar Mac" }
        var journal: URL { root.appendingPathComponent("\(role.rawValue)-events.jsonl") }
        var port: URL { root.appendingPathComponent("bootstrap-port") }
        var offer: URL { root.appendingPathComponent("pair-offer.json") }
        var command: URL { root.appendingPathComponent("\(role.rawValue)-command.json") }

        func workspaceSettingsStorage(profile: LocalProfileID) throws -> any NativeDeviceLinkSecretStorage {
            let home = root.appendingPathComponent("\(role.rawValue)-home", isDirectory: true)
            guard ProcessInfo.processInfo.environment["HOME"] == home.path,
                  ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] == home.path else {
                throw NativeMacPeerRecoveryFailure.unavailable
            }
            let directory = home.appendingPathComponent("linked-macs-" + profile.rawValue.uuidString.lowercased())
            if mkdir(directory.path, 0o700) != 0, errno != EEXIST { throw NativeMacPeerRecoveryFailure.unavailable }
            return try ProofFileStorage(directory: directory)
        }
    }

    static var configuration: Configuration!

    @State private var endpoint = NativeMacPeerTwoAppEndpoint(configuration: Self.configuration)

    var body: some Scene {
        WindowGroup("Mac peer loopback proof") {
            NativeMacPeerTwoAppView(endpoint: endpoint)
                .task { await endpoint.start() }
                .onDisappear { endpoint.stop() }
        }
        .defaultSize(width: 660, height: 690)
    }
}

private struct PairOffer: Codable {
    let linkID: String
    let code: String
}

struct ProofCommand: Codable {
    let sequence: Int
    let action: String
    var thread: String?
    var project: String?
    var text: String?
    var model: String?
    var run: String?
    var allow: Bool?
}

/// The command files are a fallback when the external AX client lacks existing
/// permission. Each command is an explicit operator step for one process.
@MainActor enum NativeMacPeerTwoAppHeadless {
    static func run(configuration: NativeMacPeerTwoAppProofApp.Configuration, capture: Bool) -> Never {
        let endpoint = NativeMacPeerTwoAppEndpoint(configuration: configuration, headless: true)
        Task {
            var previous = (try? Data(contentsOf: configuration.command))
                .flatMap { try? JSONDecoder().decode(ProofCommand.self, from: $0).sequence } ?? 0
            await endpoint.start()
            while true {
                if let bytes = try? Data(contentsOf: configuration.command),
                   let command = try? JSONDecoder().decode(ProofCommand.self, from: bytes),
                   command.sequence > previous {
                    previous = command.sequence
                    let shouldStop = endpoint.execute(command)
                    if shouldStop {
                        endpoint.stop()
                        Darwin.exit(EXIT_SUCCESS)
                    }
                }
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
        if capture {
            // Keep the main queue on the launch thread while AppKit renders the picture.
            let application = NSApplication.shared
            application.setActivationPolicy(.accessory)
            application.run()
            Darwin.exit(EXIT_SUCCESS)
        }
        dispatchMain()
    }
}

private struct ProofJournalRow: Encodable {
    let event: String
    let side: String
    let state: String
    let linkID: String?
    let comparisonWords: [String]
    let localPort: UInt16?
    let sequence: Int?
    let action: String?
    let sent: Int
    let received: Int
    let direct: Int
    let relay: Int
    let duplicates: Int
    let fallback: Int
    let webState: String
    let web: Int
    let staged: Bool
    let interrupted: Bool
    let failure: String?
}

/// The initial non-Web proof stays in memory. The joined proof uses private
/// scratch files for a profile and a separate recovery witness on each Mac.
@MainActor @Observable final class NativeMacPeerTwoAppEndpoint {
    let configuration: NativeMacPeerTwoAppProofApp.Configuration
    var status = "Opening the local proof transport…"
    var problem: String?
    var offerCode: String?
    var comparisonWords: [String] = []
    var linkedID: String?
    var consent: NativeMacPeerDirectConsent?
    private(set) var savedHomeNetworkChoice: Bool?
    private(set) var homeNetworkOffNotSaved = false
    private(set) var savedFusionWebChoice: Bool?
    private(set) var canManageSavedWebPause = false
    @ObservationIgnored private var lastAutomaticWebAttempt: ContinuousClock.Instant?
    @ObservationIgnored private var automaticWebTask: Task<Void, Never>?
    var sentCount = 0
    var receivedCount = 0
    var routeCounts = "Direct 0 · relay 0 · duplicates 0 · fallback 0"
    var pairingStarted = false
    private(set) var webState: NativeMacPeerLink.WebFallbackDisplayState = .off
    private(set) var chatSession: NativeMacApplicationSession?
    private(set) var workspaceSharedIDs = Set<UUID>()

    @ObservationIgnored var onWorkspacePairChange: (() -> Void)?
    @ObservationIgnored private var relay: NativeMacPeerLocalBootstrap?
    @ObservationIgnored private var owner: NativeMacPeerLink?
    @ObservationIgnored private var listenTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private let headless: Bool
    @ObservationIgnored private let directTransport: NativeMacPeerDirectTransport
    @ObservationIgnored private let nearbyProvisioning: NativeMacPeerNearbyProvisioning?
    @ObservationIgnored private var loseNextReceipt = false
    @ObservationIgnored private var lastConsentState: NativeMacPeerDirectConsent.State?
    @ObservationIgnored private var lastWords: [String] = []
    @ObservationIgnored private var webConfigured = false
    @ObservationIgnored private var restoring = false
    @ObservationIgnored private var lastWebCount = 0
    @ObservationIgnored private var lastStaged = false
    @ObservationIgnored private var lastInterrupted = false
    @ObservationIgnored private var chatFixture: NativeMacLinkedChatProofFixture?
    @ObservationIgnored private var localApprovals: [String: UUID] = [:]
    @ObservationIgnored private var lastChatSnapshot: Data?
    @ObservationIgnored private var chatClockOffset: Int64 = 0

    init(configuration: NativeMacPeerTwoAppProofApp.Configuration, headless: Bool = false,
         directTransport: NativeMacPeerDirectTransport = .loopback,
         nearbyProvisioning: NativeMacPeerNearbyProvisioning? = nil) {
        self.configuration = configuration
        self.headless = headless
        self.directTransport = nearbyProvisioning?.transport ?? directTransport
        self.nearbyProvisioning = nearbyProvisioning
    }

    var canBeginOffer: Bool {
        configuration.role == .host && owner != nil && !pairingStarted && !restoring
    }
    var canJoin: Bool {
        configuration.role == .join && owner != nil && !pairingStarted && !restoring
    }
    var canApprove: Bool { !comparisonWords.isEmpty && linkedID == nil }
    var isLinked: Bool { linkedID != nil }
    var usesWeb: Bool { webConfigured }
    var canApproveWeb: Bool { consent?.state == .connected && owner?.canApproveWebFallback == true }

    func start() async {
        guard !started else { return }
        started = true
        var step = "input"
        do {
            let relay: NativeMacPeerLocalBootstrap
            let recovery: NativeMacPeerRecoveryStore
            let web: NativeMacPeerWebFallbackClient?
            let localOnly = configuration.workspaceRoute == .direct
            if let nearbyProvisioning {
                guard headless else { throw NativeMacPeerLink.Failure.unavailable }
                step = "protected nearby recovery"
                let prepared = try await nearbyProvisioning.open(allowWeb: !localOnly) { [weak self] in
                    self?.stopped == false
                }
                relay = prepared.relay
                recovery = prepared.recovery
                web = localOnly ? nil : nearbyProvisioning.web
                restoring = true
            } else if let inputs = try ProofWebInputs.load(root: configuration.root, role: configuration.role) {
                step = "grant"
                let selected = try inputs.client()
                step = "storage"
                let storage = try proofWebStorage()
                restoring = try storage.profile.load() != nil || storage.witness.load() != nil
                recovery = NativeMacPeerRecoveryStore(installation: selected.installationID,
                    profile: storage.profile, witness: storage.witness)
                var resumedLinkID: String?
                if localOnly {
                    web = nil
                    if restoring {
                        step = "direct restart record"
                        let binding = try NativeMacPeerLocalBootstrap.joinedProofBinding(selected.grant)
                        let saved = try recovery.load(binding: binding)
                        guard saved.webEnrollment == nil,
                              saved.pairRole == (configuration.role == .host ? .host : .guest) else {
                            throw NativeMacPeerRecoveryFailure.unavailable
                        }
                        resumedLinkID = saved.paired.linkId
                    }
                } else {
                    step = "discovery"
                    let capabilities = try await selected.transport.fallbackCapabilities()
                    web = NativeMacPeerWebFallbackClient(grant: selected.grant, installationID: selected.installationID,
                        advertised: capabilities.contains(NativeMacPeerWebFallbackClient.capability),
                        pauseAdvertised: capabilities.contains(NativeMacPeerWebFallbackClient.pauseCapability),
                        transport: selected.transport, authorize: {})
                }
                step = "local transport"
                if restoring && !localOnly {
                    relay = try .disconnected(joinedProofGrant: selected.grant)
                } else if configuration.role == .host {
                    relay = try await .host(joinedProofGrant: selected.grant, resuming: resumedLinkID)
                    try String(relay.port).write(to: configuration.port, atomically: true, encoding: .utf8)
                } else {
                    let port = try await waitForPort()
                    relay = try await .connect(port: port, joinedProofGrant: selected.grant, resuming: resumedLinkID)
                }
            } else {
                let issuer = try NativeIssuer(NativeMacPeerLocalBootstrap.fixtureOrigin)
                let account = NativeDeviceLinkCrypto.accountBinding(
                    issuer: issuer.rawValue, ownerID: "synthetic-\(configuration.root.lastPathComponent)")
                let binding = NativeDeviceLinkBinding(issuer: issuer, sessionID: UUID(), accountBinding: account)
                recovery = NativeMacPeerRecoveryStore(installation: UUID(), profile: ProofMemoryStorage(),
                                                      witness: ProofMemoryStorage())
                web = nil
                if configuration.role == .host {
                    relay = try await .host(binding: binding)
                    try String(relay.port).write(to: configuration.port, atomically: true, encoding: .utf8)
                } else {
                    let port = try await waitForPort()
                    relay = try await .connect(port: port, binding: binding)
                }
            }
            guard !stopped, !Task.isCancelled else { relay.close(); return }
            step = "owner"
            guard let owner = NativeMacPeerLink(enabled: true, relay: relay, recovery: recovery,
                directEnabled: true, allowHomeNetworkAfterComparison: headless,
                host: { [weak self] _ in self?.received() },
                controller: { [weak self] _ in self?.received() }) else {
                throw NativeMacPeerLink.Failure.unavailable
            }
            if let web { try owner.configureWebFallback(web) }
            webConfigured = web != nil
            self.relay = relay
            self.owner = owner
            status = configuration.role == .host ? "Ready to create a local pairing offer." : "Ready to join the local pairing offer."
            if restoring { status = "Ready to open this Mac’s saved link." }
            journal(restoring ? "transport.restore-ready" : "transport.ready")
            if !restoring || localOnly || (nearbyProvisioning != nil && relay.hasLocalCarrier) {
                listenTask = Task { [weak self, owner] in
                    while let self, !Task.isCancelled, !self.stopped {
                        do { try await owner.listen() }
                        catch { self.problem = "Local relay stopped: \(error.localizedDescription)" }
                        try? await Task.sleep(for: .milliseconds(25))
                    }
                }
            }
            refreshTask = Task { [weak self] in
                while let self, !Task.isCancelled, !self.stopped {
                    self.refresh()
                    try? await Task.sleep(for: .milliseconds(25))
                }
            }
        } catch {
            problem = "Local proof could not start: \(error.localizedDescription)"
            status = "Local proof unavailable"
            let description = (error as? LocalizedError)?.errorDescription ?? String(describing: type(of: error))
            journal("transport.failed", failure: "\(step) · \(description)")
        }
    }

    func beginOffer() {
        guard canBeginOffer, let owner else { return }
        pairingStarted = true
        Task {
            do {
                let offered = try await owner.beginOffer()
                let encoded = try JSONEncoder().encode(PairOffer(linkID: offered.linkID, code: offered.code))
                try encoded.write(to: configuration.offer, options: .atomic)
                offerCode = offered.code
                status = "Offer created. Join on Juniper Mac, then compare words on both Macs."
                journal("pair.offer")
            } catch { fail(error, action: "create offer") }
        }
    }

    func joinOffer(code: String? = nil) {
        guard canJoin, let owner else { return }
        pairingStarted = true
        Task {
            do {
                let offer = try JSONDecoder().decode(PairOffer.self, from: Data(contentsOf: configuration.offer))
                guard code.map({ $0 == offer.code }) ?? true else {
                    pairingStarted = false
                    problem = "That pairing code doesn’t match. Check the other Mac and try again."
                    return
                }
                problem = nil
                try await owner.claim(linkID: offer.linkID, code: offer.code)
                status = "Claim sent. Compare the words shown on both Macs."
                journal("pair.claim")
            } catch { fail(error, action: "join offer") }
        }
    }

    func approveComparison() {
        guard canApprove, let owner else { return }
        Task {
            do {
                try await owner.approveComparison()
                comparisonWords = []
                status = "Comparison approved on this Mac. Waiting for the other Mac."
                journal("pair.approved")
            } catch { fail(error, action: "approve comparison") }
        }
    }

    func sendProbe(requiringPeerReceipt: Bool = false) {
        guard isLinked, let owner else { return }
        Task {
            do {
                try await owner.send(.listProjects(requestId: "mac-peer-proof-\(UUID().uuidString)"),
                                     requiringPeerReceipt: requiringPeerReceipt)
                sentCount += 1
                journal("application.sent")
            } catch { fail(error, action: "send probe") }
        }
    }

    func interrupt(_ reason: String) {
        guard isLinked else { return }
        consent?.interrupt()
        status = "\(reason). The saved link remains; direct connection needs fresh consent."
        journal(reason == "Simulated sleep" ? "fault.sleep" : "fault.address-change")
    }

    func dropDirect() {
        guard isLinked else { return }
        owner?.disconnectDirect()
        status = "Direct socket closed. The saved link remains."
        journal("fault.direct-loss")
    }

    func unpair() {
        guard isLinked || canManageSavedWebPause, let owner else { return }
        Task {
            do {
                try await owner.revoke()
                chatSession?.close(revoked: true)
                chatSession = nil
                chatFixture = nil
                workspaceSharedIDs = []
                consent = nil
                linkedID = nil
                canManageSavedWebPause = false
                status = "Unpaired. This proof session is complete."
                journal("pair.revoked")
                onWorkspacePairChange?()
            } catch { fail(error, action: "unpair") }
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        listenTask?.cancel()
        refreshTask?.cancel()
        disableChats()
        owner?.suspendWorkspaceLink()
        relay?.close()
        journal("transport.closed")
    }

    func enableChats(discover: Bool, workspaceOwner: LocalProfileID? = nil,
                     accountIsCurrent: @escaping @MainActor () -> Bool = { true }) throws {
        guard chatSession == nil, let owner, let scope = owner.applicationScope else { throw NativeMacPeerLink.Failure.notPaired }
        let home = configuration.root.appendingPathComponent("\(configuration.role.rawValue)-home")
        guard ProcessInfo.processInfo.environment["HOME"] == home.path,
              ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] == home.path else {
            throw NativeMacPeerRecoveryFailure.unavailable
        }
        let suffix = workspaceOwner == nil ? "" :
            "-" + NativeDeviceLinkCrypto.base64url(NativeDeviceLinkCrypto.hash(Data(scope.linkID.utf8)))
        let directory = home.appendingPathComponent("paired-chat" + suffix, isDirectory: true)
        if mkdir(directory.path, 0o700) != 0, errno != EEXIST { throw NativeMacPeerRecoveryFailure.unavailable }
        let storage = try ProofFileStorage(directory: directory)
        let metadata = directory.appendingPathComponent("profile", isDirectory: true)
        if mkdir(metadata.path, 0o700) != 0, errno != EEXIST { throw NativeMacPeerRecoveryFailure.unavailable }
        let ownerStorage = try ProofFileStorage(directory: metadata)
        let profileID: LocalProfileID
        if let bytes = try ownerStorage.load() {
            profileID = try JSONDecoder().decode(LocalProfileID.self, from: bytes)
            guard workspaceOwner.map({ $0 == profileID }) ?? true else { throw NativeMacPeerRecoveryFailure.differentAccount }
        } else {
            profileID = workspaceOwner ?? .init()
            try ownerStorage.replace(JSONEncoder().encode(profileID), expected: nil)
        }
        let restartableHistory = workspaceOwner != nil && configuration.workspaceRoute != nil
        let projectName = workspaceOwner.map { _ in
            configuration.role == .host ? "Trail Notebook" : "Workshop Notes"
        }
        let fixture = NativeMacLinkedChatProofFixture(name: configuration.name, profileID: profileID,
                                                       projectName: projectName, longHistory: restartableHistory)
        if restartableHistory {
            let history = directory.appendingPathComponent("history", isDirectory: true)
            if mkdir(history.path, 0o700) != 0, errno != EEXIST { throw NativeMacPeerRecoveryFailure.unavailable }
            try fixture.useWorkspaceHistory(ProofFileStorage(directory: history))
            fixture.onStorageFailure = { [weak self] error in self?.fail(error, action: "save fixture history") }
        }
        let host = NativeDeviceLinkHost(storage: storage, names: NativeDeviceLinkNames { fixture.name },
            now: { [weak self] in Int64(Date().timeIntervalSince1970 * 1_000) + (self?.chatClockOffset ?? 0) })
        guard let session = try NativeMacApplicationSession(peer: owner, host: host, owner: profileID,
            peerName: configuration.peerName, projects: fixture.projects, models: fixture.models, library: fixture.library,
            start: fixture.start, accountIsCurrent: accountIsCurrent, restoreSavedShares: workspaceOwner != nil, report: { [weak self] error in self?.fail(error, action: "receive linked chat") }) else {
            throw NativeMacPeerLink.Failure.notPaired
        }
        fixture.onChange = { [weak host] in host?.libraryMayHaveChanged() }
        chatFixture = fixture
        chatSession = session
        workspaceSharedIDs = Set(host.macSharedProjectIDs.compactMap(UUID.init(uuidString:)))
        if discover { session.discover() }
        writeChatSnapshot()
    }

    var workspaceProjects: [NativeDeviceLinkHost.ProjectChoice] { chatFixture?.projects() ?? [] }

    func setWorkspaceShares(_ ids: Set<UUID>) throws {
        guard let chatSession else { throw NativeMacPeerLink.Failure.notPaired }
        try chatSession.host.updateMacShares(Set(ids.map { $0.uuidString.lowercased() }))
        workspaceSharedIDs = Set(chatSession.host.macSharedProjectIDs.compactMap(UUID.init(uuidString:)))
    }

    func resumeSavedWorkspacePair() {
        guard restoring, !pairingStarted, !stopped else { return }
        restore()
    }

    func cancelWorkspacePairing() {
        guard !isLinked else { return }
        owner?.suspendWorkspaceLink()
        pairingStarted = false
        comparisonWords = []
        offerCode = nil
    }

    func disableChats() {
        chatSession?.close()
        writeChatSnapshot()
        chatSession = nil
        chatFixture = nil
        workspaceSharedIDs = []
        localApprovals.removeAll()
    }

    /// Returns true only for the exact stop command. A refused command is
    /// journaled; it never turns pairing or consent into an implicit approval.
    func execute(_ command: ProofCommand) -> Bool {
        let accepted: Bool
        switch command.action {
        case "begin-offer":
            accepted = canBeginOffer
            if accepted { beginOffer() }
        case "join-offer":
            accepted = canJoin
            if accepted { joinOffer() }
        case "approve-comparison":
            accepted = canApprove
            if accepted { approveComparison() }
        case "consent-on":
            accepted = isLinked && consent != nil
            if accepted { consent?.setEnabled(true) }
        case "ask":
            accepted = isLinked && (consent?.state == .ready || consent?.state == .declined || consent?.state == .fallback)
            if accepted { consent?.ask() }
        case "allow":
            accepted = isLinked && consent?.state == .request
            if accepted { consent?.allow() }
        case "decline":
            accepted = isLinked && consent?.state == .request
            if accepted { consent?.decline() }
        case "direct-off":
            accepted = isLinked && consent?.isEnabled == true
            if accepted { consent?.turnOff() }
        case "send":
            accepted = isLinked
            if accepted { sendProbe() }
        case "send-for-application":
            accepted = headless && webConfigured && isLinked
            if accepted { sendProbe(requiringPeerReceipt: true) }
        case "retry-send":
            accepted = headless && webConfigured && isLinked && owner?.hasStagedMessage == true
            if accepted { retrySend() }
        case "sleep":
            accepted = isLinked
            if accepted { interrupt("Simulated sleep") }
        case "address-change":
            accepted = isLinked
            if accepted { interrupt("Simulated address change") }
        case "direct-loss":
            accepted = isLinked && owner?.isDirectConnected == true
            if accepted { dropDirect() }
        case "lose-next-receipt":
            accepted = headless && isLinked && owner?.isDirectConnected == true
            if accepted { loseNextReceipt = true }
        case "web-approve":
            accepted = headless && webConfigured && isLinked && owner?.isDirectConnected == true
            if accepted { approveWeb() }
        case "web-revoke-retry":
            accepted = headless && webConfigured && owner != nil && !isLinked
            if accepted { retryWebRevocation() }
        case "restore":
            accepted = headless && restoring && owner != nil && !pairingStarted
            if accepted { restore() }
        case "unpair":
            accepted = isLinked
            if accepted { unpair() }
        case "chat-enable":
            accepted = isLinked && chatSession == nil
            if accepted {
                do { try enableChats(discover: false) }
                catch { fail(error, action: command.action) }
            }
        case "chat-disable":
            accepted = chatSession != nil
            if accepted { disableChats() }
        case "chat-capture":
            accepted = headless && chatSession?.client.selectedThread != nil &&
                ["light", "dark"].contains(command.text ?? "")
            if accepted { captureChat(command) }
        case "host-age":
            accepted = headless && chatSession != nil
            if accepted { chatClockOffset += 65_000 }
        case "chat-connect", "chat-open", "chat-older", "chat-send", "chat-stop", "chat-decide", "chat-new",
             "chat-models", "chat-model", "model-emit", "model-approval", "model-decide", "model-finish":
            accepted = chatSession.map {
                command.action == "chat-connect" || command.action.hasPrefix("model-") || $0.client.connection == .online
            } ?? false
            if accepted { executeChat(command) }
        case "stop":
            accepted = true
        default:
            accepted = false
        }
        journal(accepted ? "command.accepted" : "command.refused",
                sequence: command.sequence, action: command.action)
        return accepted && command.action == "stop"
    }

    private func refresh() {
        guard let owner else { return }
        chatSession?.refresh()
        writeChatSnapshot()
        let currentCounts = "Direct \(owner.directDeliveryCount) · relay \(owner.relayDeliveryCount) · duplicates \(owner.duplicateDeliveryCount) · fallback \(owner.directFallbackCount)"
        if routeCounts != currentCounts {
            routeCounts = currentCounts
            journal("traffic.counters")
        }
        if canManageSavedWebPause != owner.canManageSavedWebPause {
            canManageSavedWebPause = owner.canManageSavedWebPause
            if canManageSavedWebPause { savedFusionWebChoice = owner.fusionWebPreference }
        }
        updateWebState(owner)
        if linkedID != nil && owner.linkedID == nil {
            linkedID = nil
            consent = nil
            savedHomeNetworkChoice = nil
            homeNetworkOffNotSaved = false
            savedFusionWebChoice = nil
            status = "The Macs are unpaired. This proof session is complete."
            journal("pair.revoked")
            onWorkspacePairChange?()
            return
        }
        if linkedID == nil, let id = owner.linkedID {
            linkedID = id
            let preference = owner.homeNetworkPreference
            savedHomeNetworkChoice = preference
            savedFusionWebChoice = owner.fusionWebPreference
            let direct = NativeMacPeerDirectConsent(owner: owner, localName: configuration.name,
                peerName: configuration.peerName, approvedByPairing: preference != nil, transport: directTransport)
            consent = direct
            direct.setEnabled(preference == true)
            comparisonWords = []
            status = preference == nil ? "Paired. Direct connection is off on this Mac." : "Offline"
            journal("pair.linked")
            onWorkspacePairChange?()
        } else if linkedID == nil {
            comparisonWords = owner.comparisonWords
            if !comparisonWords.isEmpty && comparisonWords != lastWords {
                lastWords = comparisonWords
                journal("pair.words")
            }
        }
        consent?.connectAutomaticallyIfReady()
        enrollWebAutomaticallyIfReady(owner)
        if let state = consent?.state, state != lastConsentState {
            lastConsentState = state
            journal("direct.\(stateName(state))")
        }
    }

    private func updateWebState(_ owner: NativeMacPeerLink) {
        let currentWebState = owner.webFallbackDisplayState
        if currentWebState != webState || owner.webDeliveryCount != lastWebCount ||
                owner.hasStagedMessage != lastStaged || owner.hasInterruptedDelivery != lastInterrupted {
            webState = currentWebState
            lastWebCount = owner.webDeliveryCount
            lastStaged = owner.hasStagedMessage
            lastInterrupted = owner.hasInterruptedDelivery
            journal("web.state")
        }
    }

    private func executeChat(_ command: ProofCommand) {
        guard let session = chatSession, let fixture = chatFixture else { return }
        Task {
            do {
                switch command.action {
                case "chat-connect": session.discover()
                case "chat-open":
                    if let thread = command.thread { try await session.client.open(thread) }
                case "chat-older":
                    try await session.client.readOlder()
                case "chat-send":
                    if let text = command.text { try await session.client.send(text) }
                case "chat-stop": try await session.client.stop()
                case "chat-decide":
                    if let allow = command.allow { try await session.client.decide(allow: allow) }
                case "chat-new":
                    if let project = command.project, let text = command.text {
                        try await session.client.startNewChat(projectID: project, prompt: text)
                    }
                case "chat-models": try await session.client.refreshModels()
                case "chat-model": try session.client.selectModel(command.model)
                case "model-emit":
                    if let run = command.run, let text = command.text { try fixture.emit(text, runID: run) }
                case "model-approval":
                    if let run = command.run { localApprovals[run] = try fixture.requestApproval(runID: run) }
                case "model-decide":
                    if let run = command.run, let allow = command.allow, let id = localApprovals[run],
                       let thread = fixture.starts.last(where: { $0.runID == run })?.threadID,
                       session.host.authorizeLocalApproval(threadID: thread, approvalID: id, allow: allow) {
                        try fixture.decideFromHost(runID: run, approvalID: id, allow: allow)
                    }
                case "model-finish":
                    if let run = command.run { try fixture.finish(runID: run) }
                default: break
                }
                writeChatSnapshot()
                journal("chat.action-completed", sequence: command.sequence, action: command.action)
            } catch { fail(error, action: command.action) }
        }
    }

    private func writeChatSnapshot() {
        guard let session = chatSession, let fixture = chatFixture else { return }
        let client = session.client
        var state: [String: Any] = [
            "connection": String(describing: client.connection),
            "projects": client.projects.map { ["id": $0.projectID, "name": $0.name] },
            "chats": client.chats.map { ["id": $0.threadID, "title": $0.title, "projectID": $0.projectID.map { $0 as Any } ?? NSNull()] },
            "history": client.history.compactMap { entry in
                entry.text.map { ["id": entry.id.uuidString.lowercased(), "text": $0] }
            },
            "hasOlder": client.olderHistory != nil,
            "isLoadingHistory": client.isLoadingHistory,
            "models": client.models.map { ["id": $0.id, "name": $0.name] },
            "starts": fixture.starts.map { [
                "runID": $0.runID, "threadID": $0.threadID.uuidString.lowercased(), "projectID": $0.projectID,
                "chatID": $0.chatID, "prompt": $0.prompt, "namesChat": $0.namesChat
            ] as [String: Any] },
            "stops": fixture.stops,
            "decisions": fixture.decisions.map { ["runID": $0.runID, "approvalID": $0.approvalID.uuidString.lowercased(), "allow": $0.allow] as [String: Any] },
            "finishes": fixture.finishes.map { ["runID": $0.runID, "reason": $0.reason.rawValue] },
            "direct": owner?.directDeliveryCount ?? 0,
            "web": owner?.webDeliveryCount ?? 0,
        ]
        if let name = client.computerName { state["computerName"] = name }
        if let thread = client.selectedThread { state["selectedThread"] = thread }
        if let run = client.activeRun {
            var item: [String: Any] = ["id": run.id, "reply": run.reply]
            if let thread = run.threadID { item["thread"] = thread }
            if let approval = run.approval { item["approvalID"] = approval.id }
            if let finish = run.finish { item["finish"] = finish.rawValue }
            if let error = run.error { item["error"] = error.rawValue }
            state["run"] = item
        }
        if let bytes = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]),
           bytes != lastChatSnapshot {
            let url = configuration.root.appendingPathComponent("\(configuration.role.rawValue)-chat-state.json")
            try? bytes.write(to: url, options: .atomic)
            lastChatSnapshot = bytes
        }
    }

    private func captureChat(_ command: ProofCommand) {
        guard let appearance = command.text else { return }
        guard Thread.isMainThread else {
            fail(NativeMacPeerLink.Failure.unavailable, action: command.action)
            return
        }
        Task {
            let dark = appearance == "dark"
            let bounds = NSRect(x: 0, y: 0, width: 1_080, height: 680)
            let root = NativeMacPeerTwoAppView(endpoint: self)
                .environment(\.colorScheme, dark ? .dark : .light)
                .frame(width: bounds.width, height: bounds.height)
            let hosting = NSHostingView(rootView: root)
            hosting.frame = bounds
            let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = hosting
            window.orderFront(nil)
            defer { window.orderOut(nil) }
            do {
                try await Task.sleep(for: .milliseconds(300))
                hosting.layoutSubtreeIfNeeded()
                guard let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
                    throw NativeMacPeerLink.Failure.unavailable
                }
                hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
                guard let image = bitmap.representation(using: .png, properties: [:]) else {
                    throw NativeMacPeerLink.Failure.unavailable
                }
                let file = configuration.root.appendingPathComponent("\(configuration.role.rawValue)-linked-chat-\(appearance).png")
                try image.write(to: file, options: .atomic)
                journal("chat.picture", sequence: command.sequence, action: command.action)
            } catch { fail(error, action: command.action) }
        }
    }

    private func received() {
        receivedCount += 1
        journal("application.received")
        if loseNextReceipt {
            loseNextReceipt = false
            owner?.disconnectDirect()
            journal("fault.receipt-lost")
        }
    }

    private func waitForPort() async throws -> UInt16 {
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if let text = try? String(contentsOf: configuration.port, encoding: .utf8),
               let port = UInt16(text), port > 0 { return port }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw NativeMacPeerLink.Failure.unavailable
    }

    private func fail(_ error: Error, action: String) {
        problem = "Could not \(action): \(error.localizedDescription)"
        let description: String
        switch error {
        case let failure as NativeMacPeerLink.Failure:
            description = "Peer transport: \(failure)"
        case let failure as NativeMacLinkedChatClient.Failure:
            description = "Linked chat: \(failure)"
        default:
            description = (error as? LocalizedError)?.errorDescription ?? String(describing: type(of: error))
        }
        journal("action.failed", action: action, failure: description)
    }

    func setWorkspaceHomeNetwork(_ allowed: Bool) throws {
        guard let consent else { return }
        if !consent.approvedByPairing {
            consent.setEnabled(allowed)
            return
        }
        if !allowed { consent.turnOff() }
        guard let owner else { throw NativeMacPeerLink.Failure.notPaired }
        defer {
            savedHomeNetworkChoice = owner.homeNetworkPreference
            homeNetworkOffNotSaved = owner.homeNetworkOffNotSaved
        }
        try owner.setHomeNetworkAllowed(allowed)
        if allowed { consent.setEnabled(true) }
        if chatSession?.client.connection == .revoked {
            disableChats()
            onWorkspacePairChange?()
        }
    }

    func setWorkspaceFusionWeb(_ allowed: Bool) throws {
        guard let owner else { throw NativeMacPeerLink.Failure.notPaired }
        if !allowed { automaticWebTask?.cancel() }
        defer {
            savedFusionWebChoice = owner.fusionWebPreference
            updateWebState(owner)
        }
        try owner.setFusionWebAllowed(allowed)
        if chatSession?.client.connection == .revoked {
            disableChats()
            onWorkspacePairChange?()
        }
    }

    func retryWorkspaceFusionWebPause() async throws {
        guard let owner else { throw NativeMacPeerLink.Failure.notPaired }
        defer {
            savedFusionWebChoice = owner.fusionWebPreference
            updateWebState(owner)
        }
        try await owner.retryFusionWebPause()
    }

    private func enrollWebAutomaticallyIfReady(_ owner: NativeMacPeerLink) {
        guard savedFusionWebChoice == true, automaticWebTask == nil, owner.canApproveWebFallback else { return }
        let now = ContinuousClock.now
        guard lastAutomaticWebAttempt.map({ $0.duration(to: now) >= .seconds(15) }) ?? true else { return }
        lastAutomaticWebAttempt = now
        automaticWebTask = Task { [weak self, weak owner] in
            guard let self, let owner else { return }
            defer { automaticWebTask = nil }
            do {
                try await owner.approveWebFallback()
                journal("web.pairing-permission-enrollment")
            } catch {
                // Keep Direct usable and try again if it remains available.
            }
        }
    }

    func approveWeb() {
        guard let owner else { return }
        Task {
            do {
                try await owner.approveWebFallback()
                journal("web.approval-recorded")
            } catch { fail(error, action: "approve Web fallback") }
        }
    }

    private func retrySend() {
        guard let owner else { return }
        Task {
            do {
                try await owner.sendPending()
                sentCount += 1
                journal("application.sent")
            } catch { fail(error, action: "retry staged send") }
        }
    }

    private func retryWebRevocation() {
        guard let owner else { return }
        Task {
            do {
                let revoked = try await owner.retryWebRevocation()
                journal(revoked ? "web.revocation-recorded" : "web.no-revocation-pending")
            } catch { fail(error, action: "retry Web unpair") }
        }
    }

    private func restore() {
        guard let owner else { return }
        pairingStarted = true
        Task {
            do {
                try await owner.restore()
                journal("pair.restore-started")
            } catch { fail(error, action: "open saved pair") }
        }
    }

    private func proofWebStorage() throws -> (profile: ProofFileStorage, witness: ProofFileStorage) {
        let role = configuration.role.rawValue
        let home = configuration.root.appendingPathComponent("\(role)-home", isDirectory: true)
        guard ProcessInfo.processInfo.environment["HOME"] == home.path,
              ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] == home.path else {
            throw NativeMacPeerRecoveryFailure.unavailable
        }
        let witness = configuration.root.appendingPathComponent("\(role)-protected-witness", isDirectory: true)
        if mkdir(witness.path, 0o700) != 0, errno != EEXIST { throw NativeMacPeerRecoveryFailure.unavailable }
        return (try ProofFileStorage(directory: home), try ProofFileStorage(directory: witness))
    }

    private func stateName(_ state: NativeMacPeerDirectConsent.State) -> String {
        switch state {
        case .off: "off"
        case .ready: "ready"
        case .asking: "asking"
        case .request: "request"
        case .connecting: "connecting"
        case .declined: "declined"
        case .connected: "connected"
        case .fallback: "fallback"
        case .turnedOff: "turned-off"
        }
    }

    private func journal(_ event: String, sequence: Int? = nil, action: String? = nil,
                         failure: String? = nil) {
        let owner = self.owner
        let row = ProofJournalRow(event: event, side: configuration.role.rawValue,
            state: consent.map { stateName($0.state) } ?? "unpaired", linkID: linkedID,
            comparisonWords: comparisonWords, localPort: consent?.lastLocalPort,
            sequence: sequence, action: action, sent: sentCount, received: receivedCount,
            direct: owner?.directDeliveryCount ?? 0, relay: owner?.relayDeliveryCount ?? 0,
            duplicates: owner?.duplicateDeliveryCount ?? 0, fallback: owner?.directFallbackCount ?? 0,
            webState: owner?.webFallbackDisplayState.rawValue ?? "off", web: owner?.webDeliveryCount ?? 0,
            staged: owner?.hasStagedMessage ?? false, interrupted: owner?.hasInterruptedDelivery ?? false,
            failure: failure)
        guard let encoded = try? JSONEncoder().encode(row) else { return }
        let url = configuration.journal
        var contents = (try? Data(contentsOf: url)) ?? Data()
        contents.append(encoded)
        contents.append(10)
        try? contents.write(to: url, options: .atomic)
    }
}

private struct ProofWebInputs: Decodable {
    struct Issued: Decodable {
        let installationId: UUID
        let sessionId: UUID
        let accessToken: String
        let expiresAt: String
        let account: NativeAccount
        let capabilities: [String]
    }

    let issuer: NativeIssuer
    let origin: NativeIssuer
    let ownerBinding: String
    let grant: Issued

    static func load(root: URL, role: NativeMacPeerTwoAppProofApp.Configuration.Role) throws -> Self? {
        let file = root.appendingPathComponent("\(role.rawValue)-home/web-proof-config.json")
        var info = stat()
        if lstat(file.path, &info) != 0 {
            guard errno == ENOENT else { throw NativeDeviceLinkRelayError.invalidResponse }
            if FileManager.default.fileExists(atPath: root.appendingPathComponent("web-proof-config.json").path) {
                throw NativeDeviceLinkRelayError.sessionUnavailable
            }
            return nil
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_mode & 0o777 == 0o600, (1...32_768).contains(info.st_size) else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
        let bytes = try Data(contentsOf: file)
        try StrictLocalJSONDocument.validate(bytes)
        return try JSONDecoder().decode(Self.self, from: bytes)
    }

    func client() throws
        -> (grant: NativeSessionGrant, installationID: UUID, transport: ProofWebLoopbackTransport) {
        let selected = grant
        guard selected.account.ownerId.hasPrefix("fusion-"),
              selected.account.email == "joined-mac-fixture@example.test",
              ownerBinding == NativeDeviceLinkCrypto.accountBinding(issuer: issuer.rawValue,
                                                                  ownerID: selected.account.ownerId) else {
            throw NativeDeviceLinkRelayError.sessionUnavailable
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let expiry = formatter.date(from: selected.expiresAt), expiry > Date(),
              Set(selected.capabilities).count == selected.capabilities.count,
              selected.capabilities.compactMap(NativeHostedConsentScope.init(rawValue:)) == [.deviceLink] else {
            throw NativeDeviceLinkRelayError.sessionUnavailable
        }
        let session = try NativeSession(issuer: issuer, sessionId: selected.sessionId, account: selected.account,
            expiresAt: expiry, capabilities: selected.capabilities.compactMap(NativeCapability.init(rawValue:)),
            consentScope: .deviceLink)
        let transport = try ProofWebLoopbackTransport(issuer: issuer, origin: origin)
        return (NativeSessionGrant(session: session, accessToken: try NativeAccessToken(selected.accessToken)),
                selected.installationId, transport)
    }
}

/// Only this explicit Debug fixture carries the Web issuer's existing local
/// HTTP endpoint. Both authorities are the same literal loopback socket.
private struct ProofWebLoopbackTransport: NativeHTTPTransport {
    private static let discovery = "/api/native/v1/capabilities"
    private static let fallback = "/api/native/v1/device-link-fallback"
    private let issuer: NativeIssuer
    private let origin: NativeIssuer
    private let upstream = CookieFreeNativeHTTPTransport()

    init(issuer: NativeIssuer, origin: NativeIssuer) throws {
        guard issuer.url.scheme == "https", origin.url.scheme == "http",
              issuer.url.host == "127.0.0.1", origin.url.host == "127.0.0.1",
              let port = issuer.url.port, origin.url.port == port else {
            throw NativeDeviceLinkRelayError.sessionUnavailable
        }
        self.issuer = issuer
        self.origin = origin
    }

    func fallbackCapabilities() async throws -> Set<String> {
        struct Discovery: Decodable {
            let protocolVersion: Int
            let issuer: NativeIssuer
            let capabilities: [String]
        }
        var request = URLRequest(url: issuer.endpoint(Self.discovery))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("1", forHTTPHeaderField: "X-Fusion-Native-Protocol")
        request.setValue("1", forHTTPHeaderField: "X-Fusion-Hosted-Protocol")
        request.httpShouldHandleCookies = false
        let response = try await send(request, maximumResponseBytes: 16_384)
        guard response.statusCode == 200, response.mimeType == "application/json" else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
        try StrictLocalJSONDocument.validate(response.data)
        let value = try JSONDecoder().decode(Discovery.self, from: response.data)
        guard value.protocolVersion == 1, value.issuer == issuer else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
        return Set(value.capabilities)
    }

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        guard let expected = request.url, [Self.discovery, Self.fallback].contains(expected.path),
              expected == issuer.endpoint(expected.path) else {
            throw NativeDeviceLinkRelayError.sessionUnavailable
        }
        let local = origin.endpoint(expected.path)
        var rewritten = request
        rewritten.url = local
        let reply = try await upstream.send(rewritten, maximumResponseBytes: maximumResponseBytes)
        guard reply.url == local else { throw NativeDeviceLinkRelayError.invalidResponse }
        return NativeHTTPResult(statusCode: reply.statusCode, url: expected, mimeType: reply.mimeType,
                                data: reply.data, retryAfter: reply.retryAfter)
    }
}

/// Durable for the joined proof's process restarts. Each instance owns a
/// 0600 file in its 0700 scratch directory. Linux/production stores are not used.
final class ProofFileStorage: NativeDeviceLinkSecretStorage, @unchecked Sendable {
    private let directory: URL
    private let record: URL
    private let lock: URL

    init(directory: URL) throws {
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), info.st_mode & 0o777 == 0o700 else {
            throw NativeMacPeerRecoveryFailure.unavailable
        }
        self.directory = directory
        record = directory.appendingPathComponent("peer-recovery")
        lock = directory.appendingPathComponent("peer-recovery-lock")
    }

    func load() throws -> Data? { try withLock { try read() } }

    func save(_ data: Data) throws { try withLock { try write(data) } }

    func delete() throws {
        try withLock {
            if unlink(record.path) != 0, errno != ENOENT { throw NativeMacPeerRecoveryFailure.unavailable }
        }
    }

    func replace(_ data: Data, expected: Data?) throws {
        try withLock {
            guard try read() == expected else { throw NativeDeviceLinkStorageError.recordChanged }
            try write(data)
        }
    }

    private func withLock<T>(_ body: () throws -> T) throws -> T {
        let descriptor = open(lock.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw NativeMacPeerRecoveryFailure.unavailable }
        defer { _ = close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw NativeMacPeerRecoveryFailure.unavailable }
        return try body()
    }

    private func read() throws -> Data? {
        let descriptor = open(record.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        if descriptor < 0 {
            guard errno == ENOENT else { throw NativeMacPeerRecoveryFailure.unavailable }
            return nil
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_mode & 0o777 == 0o600, (1...524_288).contains(info.st_size) else {
            throw NativeMacPeerRecoveryFailure.damaged
        }
        return try handle.readToEnd()
    }

    private func write(_ data: Data) throws {
        let stage = directory.appendingPathComponent("peer-recovery-\(UUID().uuidString)")
        let descriptor = open(stage.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw NativeMacPeerRecoveryFailure.unavailable }
        defer { _ = unlink(stage.path) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        guard rename(stage.path, record.path) == 0 else { throw NativeMacPeerRecoveryFailure.unavailable }
    }
}

private final class ProofMemoryStorage: NativeDeviceLinkSecretStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Data?

    func load() throws -> Data? { lock.withLock { bytes } }
    func save(_ data: Data) throws { lock.withLock { bytes = data } }
    func delete() throws { lock.withLock { bytes = nil } }
    func replace(_ data: Data, expected: Data?) throws {
        try lock.withLock {
            guard bytes == expected else { throw NativeDeviceLinkStorageError.recordChanged }
            bytes = data
        }
    }
}

@MainActor private struct NativeMacPeerTwoAppView: View {
    let endpoint: NativeMacPeerTwoAppEndpoint
    @State private var chatSelection: String?
    @State private var newProjectID: String?

    var body: some View {
        if let session = endpoint.chatSession {
            chatWorkspace(session.client)
        } else {
            pairingWorkspace
        }
    }

    private func chatWorkspace(_ client: NativeMacLinkedChatClient) -> some View {
        NavigationSplitView {
            ScrollView {
                NativeMacLinkedSidebarSection(client: client, selection: $chatSelection,
                    openChat: { chatSelection = $0; newProjectID = nil },
                    onNewChat: { newProjectID = $0; chatSelection = nil })
                    .padding(.horizontal, Spectrum.Space.sm)
            }
            .background(Spectrum.rail)
            .navigationSplitViewColumnWidth(min: 218, ideal: 245)
            .toolbar {
                Button("Turn off linked chats") { endpoint.disableChats() }
                    .accessibilityIdentifier("linkedMac.disable")
            }
        } detail: {
            NativeMacLinkedChatView(client: client, threadID: chatSelection, newProjectID: newProjectID)
        }
        .onChange(of: client.selectedThread) { _, selected in
            if newProjectID != nil, let selected { chatSelection = selected; newProjectID = nil }
        }
        .onAppear {
            if chatSelection == nil, newProjectID == nil { chatSelection = client.selectedThread }
        }
    }

    private var pairingWorkspace: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("\(endpoint.configuration.name) · loopback proof")
                    .font(.title2.weight(.semibold))
                Text("Synthetic profile · localhost only")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(endpoint.status)
                    .accessibilityIdentifier("macPeerProof.status")
                if let problem = endpoint.problem {
                    Text(problem).foregroundStyle(.red).accessibilityIdentifier("macPeerProof.error")
                }
                Divider()
                if endpoint.linkedID == nil {
                    pairing
                } else if let consent = endpoint.consent {
                    NativeMacPeerConsentView(consent: consent, fixtureTransport: true)
                    if endpoint.usesWeb {
                        Text("Use Fusion Web if the direct connection drops. Both Macs must allow it.")
                            .font(.callout)
                        if endpoint.webState == .active {
                            Text("Fusion Web fallback is on")
                        } else {
                            Button("Allow Fusion Web fallback on this Mac") { endpoint.approveWeb() }
                                .disabled(!endpoint.canApproveWeb)
                                .accessibilityIdentifier("macPeerProof.webApprove")
                            if endpoint.webState == .pending { Text("Waiting for both Macs") }
                        }
                    }
                    Divider()
                    Button("Enable linked chats") {
                        do { try endpoint.enableChats(discover: true) }
                        catch { endpoint.problem = "Linked chats could not start." }
                    }
                    .accessibilityIdentifier("linkedMac.enable")
                    HStack {
                        Button("Send test message") { endpoint.sendProbe() }
                            .accessibilityIdentifier("macPeerProof.send")
                        Text("Submitted \(endpoint.sentCount) · Received \(endpoint.receivedCount)")
                            .accessibilityIdentifier("macPeerProof.receipts")
                    }
                    Text(endpoint.routeCounts)
                        .font(.caption.monospacedDigit())
                        .accessibilityIdentifier("macPeerProof.routeCounts")
                    HStack {
                        Button("Simulate sleep") { endpoint.interrupt("Simulated sleep") }
                            .accessibilityIdentifier("macPeerProof.sleep")
                        Button("Simulate address change") { endpoint.interrupt("Simulated address change") }
                            .accessibilityIdentifier("macPeerProof.addressChange")
                        Button("Drop direct socket") { endpoint.dropDirect() }
                            .accessibilityIdentifier("macPeerProof.dropDirect")
                    }
                    Button("Unpair these Macs", role: .destructive) { endpoint.unpair() }
                        .accessibilityIdentifier("macPeerProof.unpair")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
        .frame(minWidth: 600, minHeight: 550)
    }

    private var pairing: some View {
        VStack(alignment: .leading, spacing: 12) {
            if endpoint.configuration.role == .host {
                Button("Begin pairing on Cedar Mac") { endpoint.beginOffer() }
                    .disabled(!endpoint.canBeginOffer)
                    .accessibilityIdentifier("macPeerProof.beginOffer")
                if let code = endpoint.offerCode {
                    Text("Pairing code: \(code)")
                        .accessibilityIdentifier("macPeerProof.code")
                }
            } else {
                Button("Join pairing on Juniper Mac") { endpoint.joinOffer() }
                    .disabled(!endpoint.canJoin)
                    .accessibilityIdentifier("macPeerProof.joinOffer")
            }
            if !endpoint.comparisonWords.isEmpty {
                Text("Compare these words on both Macs:")
                Text(endpoint.comparisonWords.joined(separator: " · "))
                    .font(.headline)
                    .accessibilityIdentifier("macPeerProof.comparisonWords")
                Button("Yes, these words match on this Mac") { endpoint.approveComparison() }
                    .disabled(!endpoint.canApprove)
                    .accessibilityIdentifier("macPeerProof.approveComparison")
            }
        }
    }
}
#endif
