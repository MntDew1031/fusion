#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
import AppKit
import Foundation
import FusionCore
import Observation
import SwiftUI

#if FUSION_LINKED_MACS_BETA && (!FUSION_RELEASE_BUILD || FUSION_QA_PROFILE || FUSION_QA_DEVICE_LINK)
#error("Linked Macs Beta admission requires a production release build")
#endif

extension EnvironmentValues {
    @Entry var macLinks: NativeMacLinkedDevices? = nil
}

/// Owns the Linked Macs settings and lifetime independently of the phone host.
@MainActor @Observable final class NativeMacLinkedDevices {
    struct Scope: Equatable {
        let profile: LocalProfileID?
        let credential: NativeCredentialKey?
    }

    struct Project: Identifiable {
        let id: UUID
        let title: String
        let isShared: Bool
    }

    struct UnpairTarget: Equatable {
        fileprivate let generation: UUID
        fileprivate let linkID: String?
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    private struct Preferences: Codable, Equatable {
        var enabled = false
    }
#endif
    private struct LocalChoices: Codable {
        var pairID: String? = nil
        var shares: Set<UUID> = []
        var paused = false
    }

    typealias OpenLocalSettings = @MainActor (LocalProfileID, NativeAccountKey?) throws -> NativeMacPeerSettingsStorage
    typealias LoadLocalProjects = @MainActor (LocalProfileID) async throws -> [NativeDeviceLinkHost.ProjectChoice]

    typealias MakeLocalCatalog = @MainActor (
        LocalProfileID, @escaping @MainActor () -> Bool, @escaping @MainActor () -> Set<String>
    ) -> NativeMacWorkspaceCatalog?

#if DEBUG && !FUSION_RELEASE_BUILD
    struct FixturePresentation: Equatable {
        enum Destination: Equatable { case thread(String), newChat(String), settings }
        let id = UUID()
        let destination: Destination
    }

    private(set) var fixturePresentation: FixturePresentation?
    private(set) var fixtureColorScheme: ColorScheme?
    @ObservationIgnored private var runningFixtureCommands = false
    @ObservationIgnored private var lastFixtureStatus: Data?

    static var workspaceFixture: NativeMacPeerTwoAppProofApp.Configuration?
    // Explicit development provisioning only. Ordinary profiles do not
    // construct a nearby listener or open its installation credential.
    static var nearbyWorkspaceFixture: NativeMacPeerNearbyProvisioning?
    static var firstPairFixture: NativeMacPeerFirstPair?
#endif
    private(set) var firstPair: NativeMacPeerFirstPair?
    private let openLocalSettings: OpenLocalSettings?
    private let openEnabledPreference: (@MainActor (LocalProfileID) -> any NativeDeviceLinkSecretStorage)?
    @ObservationIgnored private var enabledBytes: Data?
    private var unsavedOffProfiles: Set<LocalProfileID> = []
    var enabledChoiceNotSaved: Bool { scope?.profile.map(unsavedOffProfiles.contains) == true }
    private let makeWorkspaceNames: @MainActor () -> NativeDeviceLinkNames
    private var localClient: NativeMacLinkedChatClient?
    @ObservationIgnored private var localCatalogOwnerIsCurrent: (@MainActor () -> Bool)?
    @ObservationIgnored private var makeLocalCatalog: MakeLocalCatalog?
    @ObservationIgnored private var workspaceSession: NativeMacApplicationSession?
    @ObservationIgnored private var workspaceConsent: NativeMacPeerDirectConsent?
    @ObservationIgnored private var workspacePump: Task<Void, Never>?
    @ObservationIgnored private var workspaceEpoch = UUID()
    @ObservationIgnored private var loadLocalProjects: LoadLocalProjects?
    @ObservationIgnored private var localSettings: NativeMacPeerSettingsStorage?
    @ObservationIgnored private var localSettingsAccount: NativeAccountKey?
    private var localWebAccess: NativeMacPeerFirstPair.AccountAccess?
    @ObservationIgnored private var localWebGrantGeneration: UUID?
    @ObservationIgnored private var canOfferLocalWebPermission: (@MainActor () -> Bool)?
    @ObservationIgnored private var openLocalWebPermission: (@MainActor () -> Void)?
    private var unsavedWebOffPairID: String?
    @ObservationIgnored private var localChoicesBytes: Data?
    private var localChoices = LocalChoices()
    private var localProjectChoices: [Project] = []
    private var unsavedPausePairID: String?
    private var failedUnpairPairID: String?
    private(set) var isLocalUnpairing = false
#if DEBUG && !FUSION_RELEASE_BUILD
    private let nearbyFixture: NativeMacPeerNearbyProvisioning?
    private let fixture: NativeMacPeerTwoAppProofApp.Configuration?
#endif
    private var scope: Scope?
#if DEBUG && !FUSION_RELEASE_BUILD
    private var firstPairProfile: LocalProfileID?
    private var preferences = Preferences()
    private var endpoint: NativeMacPeerTwoAppEndpoint?
    @ObservationIgnored private var storage: (any NativeDeviceLinkSecretStorage)?
    @ObservationIgnored private var storedBytes: Data?
    @ObservationIgnored private var activation: Task<Void, Never>?
#endif
    private(set) var generation = UUID()
    private(set) var isEnabled = false
    private var localError: String?

    init(openLocalSettings: OpenLocalSettings? = nil,
         openEnabledPreference: (@MainActor (LocalProfileID) -> any NativeDeviceLinkSecretStorage)? = nil,
         makeWorkspaceNames: @escaping @MainActor () -> NativeDeviceLinkNames = NativeDeviceLinkNames.application) {
        self.makeWorkspaceNames = makeWorkspaceNames
        self.openEnabledPreference = openEnabledPreference
#if DEBUG && !FUSION_RELEASE_BUILD
        let fixture = Self.workspaceFixture
        let firstPair = Self.firstPairFixture
        self.fixture = fixture
        nearbyFixture = Self.nearbyWorkspaceFixture
        self.firstPair = firstPair
        self.openLocalSettings = fixture == nil && firstPair == nil ? openLocalSettings : nil
#else
        self.openLocalSettings = openLocalSettings
#endif
    }

    static func allowsInstalledBuild(track: String?) -> Bool {
#if FUSION_LINKED_MACS_BETA
        track == "beta"
#else
        true
#endif
    }

    static func production() -> NativeMacLinkedDevices? {
        guard allowsInstalledBuild(track: Bundle.main.object(forInfoDictionaryKey: "FusionBuildTrack") as? String)
        else { return nil }
        return NativeMacLinkedDevices(openLocalSettings: NativeMacPeerSettingsStorage.production,
            openEnabledPreference: NativeMacPeerSettingsStorage.enabledPreference)
    }

    var usesLocalSettings: Bool { openLocalSettings != nil }
    var isAvailable: Bool {
        if usesLocalSettings { return scope?.profile != nil }
#if DEBUG && !FUSION_RELEASE_BUILD
        if firstPair != nil {
            return firstPairProfile != nil && scope?.profile == firstPairProfile && scope?.credential == nil
        }
        return fixture != nil && storage != nil
#else
        return false
#endif
    }
    var isPaired: Bool {
        guard isEnabled else { return false }
        if let firstPair { return firstPair.isPaired }
#if DEBUG && !FUSION_RELEASE_BUILD
        return endpoint?.isLinked == true
#else
        return false
#endif
    }
    var nearbyWorkspaceLink: NativeMacPeerLink? {
        isEnabled && !localSharingPaused && !isLocalUnpairing ? firstPair?.workspaceLink : nil
    }
    var localSharingPaused: Bool {
        guard usesLocalSettings, let pairID = firstPair?.localPairID else { return false }
        return unsavedPausePairID == pairID || failedUnpairPairID == pairID || firstPair?.settingsSharingPaused == true ||
            (localChoices.pairID == pairID && localChoices.paused)
    }
    var localUnpairFailed: Bool {
        guard let pairID = firstPair?.localPairID else { return false }
        return failedUnpairPairID == pairID
    }
    var localPauseNotSaved: Bool {
        guard let pairID = firstPair?.localPairID else { return false }
        return unsavedPausePairID == pairID
    }
    var localProjectRefreshID: String? {
        isEnabled && usesLocalSettings ? firstPair?.localPairID : nil
    }
    var localSharedProjectIDs: Set<UUID> {
        guard isEnabled, !localSharingPaused, !isLocalUnpairing, localChoices.pairID == firstPair?.localPairID else { return [] }
        return localChoices.shares.intersection(localProjectChoices.map(\.id))
    }
#if DEBUG && !FUSION_RELEASE_BUILD
    var canCreatePairingCode: Bool { isEnabled && endpoint?.canBeginOffer == true }
    var canJoinPairing: Bool { isEnabled && endpoint?.canJoin == true }
    var pairingCode: String? { isEnabled ? endpoint?.offerCode : nil }
    var comparisonWords: [String] { isEnabled ? endpoint?.comparisonWords ?? [] : [] }
    var directState: NativeMacPeerDirectConsent.State? { isPaired ? endpoint?.consent?.state : nil }
    var canEnableDirect: Bool { isPaired && endpoint?.consent?.isEnabled == false }
    var canEnableWeb: Bool { isPaired && !homeNetworkApprovedByPairing && endpoint?.canApproveWeb == true }
    var canManageSavedWebPause: Bool { isEnabled && endpoint?.canManageSavedWebPause == true }
#endif
    var peerName: String? {
        guard isPaired else { return nil }
#if DEBUG && !FUSION_RELEASE_BUILD
        return endpoint?.configuration.peerName
#else
        return nil
#endif
    }
    private var canChangeFusionWebChoice: Bool {
#if DEBUG && !FUSION_RELEASE_BUILD
        isPaired || canManageSavedWebPause
#else
        isPaired
#endif
    }
    var usesFusionWeb: Bool {
        guard canChangeFusionWebChoice else { return false }
        if usesLocalSettings {
            return !localWebOffNotSaved && firstPair?.usesFusionWeb == true && firstPair?.webUnavailableReason == nil
        }
#if DEBUG && !FUSION_RELEASE_BUILD
        return endpoint?.savedFusionWebChoice == true
#else
        return false
#endif
    }
    private var localWebOffNotSaved: Bool {
        guard let pairID = firstPair?.localPairID else { return false }
        return unsavedWebOffPairID == pairID
    }
    var canTurnOffLocalFusionWeb: Bool {
        usesLocalSettings && isPaired && firstPair?.usesFusionWeb == true && !localWebOffNotSaved
    }
    var showsLocalWebStatus: Bool {
        firstPair?.hasSettingsWebPair == true || localWebAccess?.eligibleRelay != nil
    }

    var localWebStatus: String {
        if let reason = firstPair?.webUnavailableReason, canTurnOffLocalFusionWeb { return reason }
        guard usesFusionWeb else { return "Away from home: off." }
        switch firstPair?.webState {
        case .active: return "Away from home: on."
        case .pausedByOtherMac: return "Away from home: paused by the other Mac."
        default: return "Away from home: waiting for Fusion Web."
        }
    }
    var fusionWebOffNotice: String? {
        guard canChangeFusionWebChoice else { return nil }
        if usesLocalSettings, localWebOffNotSaved { return "Your choice to turn off Fusion Web wasn’t saved." }
#if DEBUG && !FUSION_RELEASE_BUILD
        let state = usesLocalSettings ? firstPair?.webState : endpoint?.webState
#else
        let state = firstPair?.webState
#endif
        switch state {
        case .offNotSaved: return "Your choice to turn off Fusion Web wasn’t saved."
        case .offUnconfirmed: return "Fusion Web is off on this Mac. Waiting for the server to confirm."
        default: return nil
        }
    }
#if DEBUG && !FUSION_RELEASE_BUILD
    var homeNetworkOffNotice: String? {
        guard isPaired, endpoint?.homeNetworkOffNotSaved == true else { return nil }
        return "Your choice to turn off the home network wasn’t saved."
    }
    var webPausedByPeer: Bool { canChangeFusionWebChoice && endpoint?.webState == .pausedByOtherMac }
    var canResumeWebLocally: Bool { canChangeFusionWebChoice && endpoint?.webState == .pausedOnThisMac }
    var homeNetworkApprovedByPairing: Bool { isPaired && endpoint?.consent?.approvedByPairing == true }
    var usesHomeNetwork: Bool {
        guard isPaired, let endpoint else { return false }
        return endpoint.savedHomeNetworkChoice ?? (endpoint.consent?.isEnabled == true)
    }
#endif
    var errorMessage: String? {
#if DEBUG && !FUSION_RELEASE_BUILD
        return localError ?? endpoint?.problem
#else
        return localError
#endif
    }

    private var currentWorkspaceSession: NativeMacApplicationSession? {
#if DEBUG && !FUSION_RELEASE_BUILD
        return workspaceSession ?? endpoint?.chatSession
#else
        return workspaceSession
#endif
    }
    var canResolveInterruptedDelivery: Bool { currentWorkspaceSession?.canResolveInterruptedDelivery == true }

    var statusText: String {
        guard isEnabled else { return "Off" }
        if isLocalUnpairing { return "Unpairing…" }
        if localSharingPaused { return "Sharing is paused on this Mac." }
        if let firstPair {
            if usesLocalSettings, firstPair.workspaceConnection == .connected {
                if nearbyWorkspaceLink?.isDirectConnected == true { return "Connected on your network" }
                if client?.connection == .online, nearbyWorkspaceLink?.canCarryApplication == true,
                   firstPair.webState == .active { return "Connected through Fusion Web" }
                if workspaceConsent?.state == .asking || workspaceConsent?.state == .connecting {
                    return "Connecting to the other Mac…"
                }
                return "Offline"
            }
            return firstPair.workspaceConnection.label
        }
#if DEBUG && !FUSION_RELEASE_BUILD
        if homeNetworkApprovedByPairing {
            if directState == .connected { return "Connected on your network" }
            if client?.connection == .online, endpoint?.webState == .active { return "Connected through Fusion Web" }
            return "Offline"
        }
        if webPausedByPeer && directState != .connected { return "Offline" }
        if canManageSavedWebPause { return "Offline" }
        if let client, client.connection == .online { return "Connected" }
        return endpoint?.status ?? "Opening linked Macs…"
#else
        return "Offline"
#endif
    }

    var client: NativeMacLinkedChatClient? {
        guard isPaired, !localSharingPaused, !isLocalUnpairing else { return nil }
#if DEBUG && !FUSION_RELEASE_BUILD
        let current = localClient ?? endpoint?.chatSession?.client
#else
        let current = localClient
#endif
        guard let client = current, client.connection != .revoked else { return nil }
        return client
    }

    var projects: [Project] {
        if usesLocalSettings, isPaired, let pairID = firstPair?.localPairID {
            return localProjectChoices.map {
                .init(id: $0.id, title: $0.title, isShared: localChoices.pairID == pairID && localChoices.shares.contains($0.id))
            }
        }
#if DEBUG && !FUSION_RELEASE_BUILD
        guard isPaired, let endpoint else { return [] }
        return endpoint.workspaceProjects.compactMap { project in
            guard let id = UUID(uuidString: project.id) else { return nil }
            return .init(id: id, title: project.name,
                         isShared: endpoint.workspaceSharedIDs.contains(id))
        }
#else
        return []
#endif
    }

    func bind(_ newScope: Scope) {
        guard newScope != scope else { return }
        if usesLocalSettings { clearLocalWebAuthority() }
        let nextAccount = newScope.credential?.account
        // An established Direct pair belongs to the same local profile and
        // its opened settings namespace. The credential only governs Web.
        if usesLocalSettings, let profile = scope?.profile, profile == newScope.profile, firstPair?.isPaired == true,
           nextAccount == nil || localSettingsAccount == nil || nextAccount == localSettingsAccount {
            scope = newScope
            return
        }
        firstPair?.cancel()
        stopTransport()
        scope = newScope
#if DEBUG && !FUSION_RELEASE_BUILD
        storage = nil
        storedBytes = nil
        preferences = .init()
#endif
        localError = nil
        if usesLocalSettings {
            firstPair = nil
            localSettings = nil
            localSettingsAccount = nil
            unsavedWebOffPairID = nil
            localChoicesBytes = nil
            localChoices = .init()
            localProjectChoices = []
            isLocalUnpairing = false
            unsavedPausePairID = nil
            failedUnpairPairID = nil
            restoreEnabledChoice(for: newScope.profile)
            return
        }
#if DEBUG && !FUSION_RELEASE_BUILD
        if let firstPair {
            // The explicitly provisioned QA app supplies its device owner at boot.
            // A later profile or account change can only close this pairing.
            if firstPairProfile == nil { firstPairProfile = newScope.profile }
            firstPair.bindSettingsOwner { [weak self] in
                self?.isEnabled == true && self?.isAvailable == true
            }
            return
        }
        // The explicitly provisioned QA connection is isolated from the normal
        // account store. Account changes close it before another scope can act.
        guard let fixture, let profile = newScope.profile, newScope.credential == nil,
              nearbyFixture.map({ $0.profileID == profile }) ?? true else { return }
        do {
            let storage = try fixture.workspaceSettingsStorage(profile: profile)
            let bytes = try storage.load()
            if let bytes { preferences = try JSONDecoder().decode(Preferences.self, from: bytes) }
            self.storage = storage
            storedBytes = bytes
            if preferences.enabled { activate(fixture, profile: profile) }
        } catch {
            localError = "Could not open the linked Mac settings for this profile."
        }
#endif
    }

    func setEnabled(_ enabled: Bool) {
        setEnabled(enabled, saveChoice: true)
    }

    private func restoreEnabledChoice(for profile: LocalProfileID?) {
        enabledBytes = nil
        guard let profile, let preference = openEnabledPreference?(profile) else { return }
        do {
            let bytes = try preference.load()
            let enabled = try bytes.map { try JSONDecoder().decode(Bool.self, from: $0) } ?? false
            enabledBytes = bytes
            if enabled, !unsavedOffProfiles.contains(profile) { setEnabled(true, saveChoice: false) }
        } catch {
            localError = "Could not read your Linked Macs choice."
        }
    }

    func retrySavingOff() {
        guard !isEnabled, enabledChoiceNotSaved, let profile = scope?.profile else { return }
        saveOff(for: profile)
    }

    private func saveOff(for profile: LocalProfileID) {
        do {
            try saveEnabledChoice(false, for: profile)
            localError = nil
        } catch {
            unsavedOffProfiles.insert(profile)
        }
    }

    private func saveEnabledChoice(_ enabled: Bool, for profile: LocalProfileID) throws {
        guard let preference = openEnabledPreference?(profile) else { return }
        let bytes = try JSONEncoder().encode(enabled)
        try preference.replace(bytes, expected: enabledBytes)
        enabledBytes = bytes
        unsavedOffProfiles.remove(profile)
    }

    private func setEnabled(_ enabled: Bool, saveChoice: Bool) {
        guard enabled != isEnabled, isAvailable else { return }
        if let openLocalSettings, let scope, let profile = scope.profile {
            if !enabled {
                clearLocalWebAuthority()
                firstPair?.cancel()
                stopTransport()
                localProjectChoices = []
                if saveChoice { saveOff(for: profile) }
                return
            }
            guard !isLocalUnpairing else { return }
            do {
                let account = localSettings == nil ? scope.credential?.account : localSettingsAccount
                let settings = try openLocalSettings(profile, account)
                let bytes = try settings.preferences.load()
                let choices = try bytes.map { try JSONDecoder().decode(LocalChoices.self, from: $0) } ?? .init()
                guard choices.shares.count <= NativeDeviceLinkHost.maximumSharedProjects,
                      choices.pairID != nil || (choices.shares.isEmpty && !choices.paused) else {
                    throw NativeDeviceLinkStorageError.invalidRecord
                }
                let pair = settings.pair
                if saveChoice { try saveEnabledChoice(true, for: profile) }
                localSettings = settings
                localSettingsAccount = account
                localChoices = choices
                localChoicesBytes = bytes
                firstPair = pair
                generation = UUID()
                isEnabled = true
                localError = nil
                pair.bindSettingsOwner { [weak self, weak pair] in
                    guard let self, let pair else { return false }
                    return self.firstPair === pair && self.scope?.profile == profile && self.isEnabled &&
                        !self.localSharingPaused && !self.isLocalUnpairing
                }
                pair.bindPairingAccount(computerName: { [weak self] in self?.makeWorkspaceNames().computerName }) {
                    [weak self, weak pair] in
                    guard let self, let pair, self.firstPair === pair, self.isEnabled, !self.localWebOffNotSaved else { return nil }
                    return self.localWebAccess
                }
                pair.observeWorkspaceCarrier { [weak self, weak pair] peer, transport in
                    guard let self, let pair, self.firstPair === pair else { return }
                    self.openWorkspaceCatalog(peer: peer, transport: transport)
                }
            } catch {
                localError = "Could not open Linked Macs on this Mac. Try again."
            }
            return
        }
#if DEBUG && !FUSION_RELEASE_BUILD
        if let firstPair {
            isEnabled = enabled
            generation = UUID()
            if !enabled { firstPair.cancel() }
            return
        }
        guard let fixture, let profile = scope?.profile else { return }
        if !enabled { stopTransport() }
        var updated = preferences
        updated.enabled = enabled
        do {
            try save(updated)
            localError = nil
            if enabled { activate(fixture, profile: profile) }
        } catch {
            localError = "Could not save this change to linked Macs."
        }
#endif
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    func makePairingCode() {
        guard canCreatePairingCode else { return }
        endpoint?.beginOffer()
    }

    func joinPairing(code: String) {
        guard canJoinPairing else { return }
        endpoint?.joinOffer(code: code.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func confirmPairing() {
        guard isEnabled else { return }
        endpoint?.approveComparison()
    }

    func cancelPairing() {
        guard isEnabled, !isPaired, let fixture, let profile = scope?.profile else { return }
        endpoint?.cancelWorkspacePairing()
        stopTransport()
        activate(fixture, profile: profile)
    }
#endif
    func bindLocalWebPermission(canOffer: @escaping @MainActor () -> Bool,
                                open: @escaping @MainActor () -> Void) {
        guard usesLocalSettings else { return }
        canOfferLocalWebPermission = canOffer
        openLocalWebPermission = open
    }

    var allowWebPermission: (@MainActor () -> Void)? {
        guard isEnabled, !isPaired, localWebAccess?.hasDeviceLinkPermission == false,
              canOfferLocalWebPermission?() == true else { return nil }
        return { [weak self] in
            guard let self, self.isEnabled, !self.isPaired, self.canOfferLocalWebPermission?() == true else { return }
            self.openLocalWebPermission?()
        }
    }

    func updateLocalWebAuthority(_ access: NativeMacPeerFirstPair.AccountAccess?, generation: UUID?,
                                 for expectedScope: Scope) {
        guard usesLocalSettings, isEnabled, scope == expectedScope else { return }
        let currentAccess = access.flatMap { value -> NativeMacPeerFirstPair.AccountAccess? in
            guard let credential = expectedScope.credential, value.account == credential.account,
                  value.web.map({ $0.binding.sessionID == credential.sessionId }) ?? true else { return nil }
            return value
        }
        localWebAccess = currentAccess
        localWebGrantGeneration = currentAccess == nil ? nil : generation
        firstPair?.updateWebAuthority(generation: localWebOffNotSaved ? nil : localWebGrantGeneration)
    }

    private func clearLocalWebAuthority() {
        localWebAccess = nil
        localWebGrantGeneration = nil
        firstPair?.updateWebAuthority(generation: nil)
    }

    func bindLocalCatalog(ownerIsCurrent: @escaping @MainActor () -> Bool = { true },
                          _ make: @escaping MakeLocalCatalog) {
        guard usesLocalSettings else { return }
        localCatalogOwnerIsCurrent = ownerIsCurrent
        makeLocalCatalog = make
    }

    private func openWorkspaceCatalog(peer: NativeMacPeerLink?, transport: NativeMacPeerDirectTransport?) {
        closeWorkspaceCatalog()
        guard let peer, let pair = firstPair, let transport, let profile = scope?.profile,
              let pairID = peer.applicationScope?.linkID, pair.localPairID == pairID,
              let storage = localSettings?.applicationStorage, let makeLocalCatalog,
              let ownerIsCurrent = localCatalogOwnerIsCurrent else { return }
        let epoch = workspaceEpoch
        let current: @MainActor () -> Bool = { [weak self, weak pair, weak peer] in
            guard let self, let pair, let peer else { return false }
            return ownerIsCurrent() && self.workspaceEpoch == epoch && self.scope?.profile == profile && self.firstPair === pair &&
                self.nearbyWorkspaceLink === peer && pair.localPairID == pairID
        }
        let shares: @MainActor () -> Set<String> = { [weak self] in
            guard let self, current(), self.localChoices.pairID == pairID else { return [] }
            return Set(self.localChoices.shares.map { $0.uuidString.lowercased() })
        }
        guard current(), let catalog = makeLocalCatalog(profile, current, shares) else { return }
        let names = makeWorkspaceNames()
        let remoteRuns = catalog.remoteRuns
        let host = NativeDeviceLinkHost(storage: storage(pairID), names: names)
        do {
            guard let session = try NativeMacApplicationSession(peer: peer, host: host, owner: profile,
                peerName: "Linked Mac", projects: { [] }, loadProjects: catalog.projects,
                models: { remoteRuns?.models() ?? .empty }, library: catalog.library,
                start: { [weak host] request, isCurrent in
                    guard let host, let remoteRuns else { throw NativePhoneRunAdmissionError(.deviceOff) }
                    return try await remoteRuns.start(host, request, isCurrent)
                },
                accountIsCurrent: current, sharedProjectIDs: shares(), actions: remoteRuns == nil ? [] : .all,
                report: { _ in }) else { return }
            let consent = NativeMacPeerDirectConsent(owner: peer, localName: names.computerName ?? "This Mac",
                peerName: "Linked Mac", approvedByPairing: true, transport: transport)
            workspaceConsent = consent
            workspaceSession = session
            localClient = session.client
            consent.setEnabled(true)
            session.discover()
            observeWorkspaceCatalog(catalog, session: session, epoch: epoch)
            workspacePump = Task { [weak self, weak pair, weak session, weak consent] in
                while !Task.isCancelled, current(), let pair, let session, let consent {
                    consent.connectAutomaticallyIfReady()
                    pair.driveWebEnrollment()
                    session.refresh()
                    do { try await Task.sleep(for: .milliseconds(250)) }
                    catch { return }
                }
                if let self, self.workspaceEpoch == epoch { self.closeWorkspaceCatalog() }
            }
        } catch {
            host.closeMacApplication(revoked: false)
            pair.cancel()
            localError = "Could not open shared chats on this Mac. Try reconnecting."
        }
    }

    private func observeWorkspaceCatalog(_ catalog: NativeMacWorkspaceCatalog,
                                         session: NativeMacApplicationSession, epoch: UUID) {
        catalog.trackChanges { [weak self, weak catalog, weak session] in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                guard let self, let catalog, let session, self.workspaceEpoch == epoch else { return }
                self.observeWorkspaceCatalog(catalog, session: session, epoch: epoch)
                session.host.libraryMayHaveChanged()
            }
        }
    }

    private func closeWorkspaceCatalog() {
        workspaceEpoch = UUID()
        workspacePump?.cancel()
        workspacePump = nil
        workspaceSession?.close()
        workspaceSession = nil
        localClient = nil
        workspaceConsent?.turnOff()
        workspaceConsent = nil
    }

    func bindLocalProjectSource(_ load: @escaping LoadLocalProjects) {
        guard usesLocalSettings else { return }
        loadLocalProjects = load
    }

    func refreshLocalProjects() async {
        guard isEnabled, let pairID = localProjectRefreshID, let profile = scope?.profile,
              let loadLocalProjects else { return }
        let generation = generation
        do {
            let choices = try await loadLocalProjects(profile)
            guard !Task.isCancelled, self.scope?.profile == profile, generation == self.generation,
                  pairID == localProjectRefreshID else { return }
            var seen: Set<UUID> = []
            localProjectChoices = choices.compactMap { choice in
                guard choice.isEligible, let id = UUID(uuidString: choice.id), seen.insert(id).inserted else { return nil }
                return .init(id: id, title: choice.name, isShared: false)
            }
        } catch {
            guard self.scope?.profile == profile, generation == self.generation, pairID == localProjectRefreshID else { return }
            localProjectChoices = []
            localError = "Could not read the projects available to share."
        }
    }

    private func choices(for pairID: String) -> LocalChoices {
        localChoices.pairID == pairID ? localChoices : .init(pairID: pairID)
    }

    private func saveLocalChoices(_ updated: LocalChoices) throws {
        guard let storage = localSettings?.preferences else { throw NativeDeviceLinkStorageError.unavailable }
        let bytes = try JSONEncoder().encode(updated)
        do { try storage.replace(bytes, expected: localChoicesBytes) }
        catch {
            guard (try? storage.load()) == bytes else { throw error }
        }
        localChoicesBytes = bytes
        localChoices = updated
    }

    func setLocalSharingPaused(_ paused: Bool) {
        guard usesLocalSettings, isEnabled, !isLocalUnpairing, let pair = firstPair, let pairID = pair.localPairID,
              paused || failedUnpairPairID != pairID else { return }
        if paused {
            unsavedPausePairID = pairID
            pair.cancel()
        }
        if pair.hasSettingsWebPair {
            do {
                try pair.setSettingsSharingPaused(paused)
                unsavedPausePairID = nil
                localError = nil
            } catch {
                if !paused { localError = "Could not resume sharing on this Mac. Try again." }
            }
            return
        }
        var updated = choices(for: pairID)
        updated.paused = paused
        do {
            try saveLocalChoices(updated)
            unsavedPausePairID = nil
            localError = nil
        } catch {
            if !paused { localError = "Could not resume sharing on this Mac. Try again." }
        }
    }

    func setShared(_ shared: Bool, projectID: UUID) {
        if usesLocalSettings {
            guard isPaired, !isLocalUnpairing, !localUnpairFailed, !localPauseNotSaved,
                  let pairID = firstPair?.localPairID,
                  projects.contains(where: { $0.id == projectID && $0.isShared != shared }) else { return }
            var updated = choices(for: pairID)
            if shared {
                guard updated.shares.count < NativeDeviceLinkHost.maximumSharedProjects else { return }
                updated.shares.insert(projectID)
            } else {
                updated.shares.remove(projectID)
            }
            do {
                try saveLocalChoices(updated)
                localError = nil
            } catch {
                localError = "Could not change which projects are shared."
                return
            }
            do {
                try workspaceSession?.host.updateMacShares(Set(updated.shares.map { $0.uuidString.lowercased() }))
            } catch {
                // The saved choice is authoritative. End the carrier if its
                // buffered catalog cannot be brought into line with it.
                firstPair?.cancel()
                localError = "Could not refresh shared chats. Try reconnecting."
            }
            return
        }
#if DEBUG && !FUSION_RELEASE_BUILD
        guard isPaired, let endpoint,
              projects.contains(where: { $0.id == projectID && $0.isShared != shared }) else { return }
        var shares = endpoint.workspaceSharedIDs
        if shared { shares.insert(projectID) }
        else { shares.remove(projectID) }
        do {
            try endpoint.setWorkspaceShares(shares)
            localError = nil
        } catch {
            localError = "Could not change which projects are shared."
        }
#endif
    }

    var unpairTarget: UnpairTarget? {
        if usesLocalSettings {
            guard isEnabled, !isLocalUnpairing, let linkID = firstPair?.localPairID else { return nil }
            return .init(generation: generation, linkID: linkID)
        }
#if DEBUG && !FUSION_RELEASE_BUILD
        guard canChangeFusionWebChoice, let endpoint else { return nil }
        return .init(generation: generation, linkID: endpoint.linkedID)
#else
        return nil
#endif
    }

    func unpair(_ target: UnpairTarget) {
        guard unpairTarget == target else { return }
        if usesLocalSettings {
            guard isEnabled, !isLocalUnpairing, let pair = firstPair, let pairID = pair.localPairID else { return }
            setLocalSharingPaused(true)
            isLocalUnpairing = true
            failedUnpairPairID = pairID
            generation = UUID()
            let profile = scope?.profile
            Task { [weak self, pair] in
                let failure: Bool
                do { try await pair.unpairWorkspace(); failure = false }
                catch { failure = true }
                guard let self, self.scope?.profile == profile, self.firstPair === pair else { return }
                self.isLocalUnpairing = false
                if failure {
                    self.localError = "Could not unpair this Mac. Sharing is paused. Try again."
                } else {
                    self.failedUnpairPairID = nil
                    self.unsavedPausePairID = nil
                    self.unsavedWebOffPairID = nil
                    self.localProjectChoices = []
                    self.localError = nil
                }
            }
            return
        }
#if DEBUG && !FUSION_RELEASE_BUILD
        guard canChangeFusionWebChoice, let endpoint else { return }
        generation = UUID()
        endpoint.unpair()
#endif
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    func enableDirect() {
        guard canEnableDirect else { return }
        setHomeNetwork(true)
    }

    func setHomeNetwork(_ allowed: Bool) {
        guard isPaired, let endpoint else { return }
        do {
            try endpoint.setWorkspaceHomeNetwork(allowed)
            localError = nil
        } catch {
            if homeNetworkOffNotice != nil { localError = nil }
            else { localError = "Couldn’t change the home network setting." }
        }
    }
#endif
    func setFusionWeb(_ allowed: Bool) {
        if usesLocalSettings {
            guard !allowed, isPaired, let firstPair, let pairID = firstPair.localPairID else { return }
            do {
                try firstPair.turnFusionWebOff()
                unsavedWebOffPairID = nil
                firstPair.updateWebAuthority(generation: localWebGrantGeneration)
                localError = nil
            } catch {
                unsavedWebOffPairID = pairID
                firstPair.updateWebAuthority(generation: nil)
            }
            return
        }
#if DEBUG && !FUSION_RELEASE_BUILD
        guard canChangeFusionWebChoice, let endpoint else { return }
        do {
            try endpoint.setWorkspaceFusionWeb(allowed)
            localError = nil
        } catch {
            if fusionWebOffNotice != nil { localError = nil }
            else { localError = "Couldn’t change the Fusion Web setting." }
        }
#endif
    }

    func retryFusionWebPause() async {
        guard fusionWebOffNotice != nil else { return }
        if usesLocalSettings { setFusionWeb(false); return }
#if DEBUG && !FUSION_RELEASE_BUILD
        guard let endpoint else { return }
        localError = nil
        // The endpoint's current choice drives the inline notice after a retry.
        try? await endpoint.retryWorkspaceFusionWebPause()
#endif
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    func requestDirect() { if isPaired { endpoint?.consent?.ask() } }
    func approveDirect() { if isPaired { endpoint?.consent?.allow() } }
    func declineDirect() { if isPaired { endpoint?.consent?.decline() } }
    func disableDirect() { setHomeNetwork(false) }
    func enableWebFallback() { if canEnableWeb { endpoint?.approveWeb() } }
#endif
    func resolveInterruptedDelivery() {
        guard canResolveInterruptedDelivery, let session = currentWorkspaceSession else { return }
        do {
            try session.resolveInterruptedDelivery()
            localError = nil
        } catch {
            localError = "The last delivery still couldn’t be confirmed. Try refreshing again."
        }
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    private func activate(_ configuration: NativeMacPeerTwoAppProofApp.Configuration, profile: LocalProfileID) {
        guard endpoint == nil else { return }
        let endpoint = NativeMacPeerTwoAppEndpoint(configuration: configuration, headless: true,
                                                     nearbyProvisioning: nearbyFixture)
        isEnabled = true
        self.endpoint = endpoint
        generation = UUID()
        endpoint.onWorkspacePairChange = { [weak self, weak endpoint] in
            guard let self, let endpoint, self.endpoint === endpoint, self.isEnabled else { return }
            self.generation = UUID()
            guard endpoint.linkedID != nil else { return }
            let current = self.generation
            do {
                try endpoint.enableChats(discover: true, workspaceOwner: profile,
                    accountIsCurrent: { [weak self, weak endpoint] in
                        guard let self, let endpoint else { return false }
                        return self.isEnabled && self.endpoint === endpoint && self.generation == current &&
                            self.scope?.profile == profile && self.scope?.credential == nil
                    })
            } catch {
                self.localError = "Could not open chats for this linked Mac."
            }
        }
        activation = Task { [weak self, weak endpoint] in
            guard let self, let endpoint else { return }
            await endpoint.start()
            guard !Task.isCancelled, self.isEnabled, self.endpoint === endpoint else { return }
            endpoint.resumeSavedWorkspacePair()
        }
    }
#endif
    func finish() {
        firstPair?.stopWebControl()
        firstPair?.cancel()
        stopTransport()
    }

    private func stopTransport() {
        closeWorkspaceCatalog()
        isEnabled = false
        generation = UUID()
#if DEBUG && !FUSION_RELEASE_BUILD
        activation?.cancel()
        activation = nil
        let running = endpoint
        endpoint = nil
        running?.stop()
#endif
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    /// Only the private QA app entry installs this fixture. Its files belong
    /// to the same two private homes used by the existing loopback proof.
    func runFixtureCommands() async {
        guard let fixture, !runningFixtureCommands else { return }
        runningFixtureCommands = true
        defer { runningFixtureCommands = false }
        var sequence = readFixtureCommand(fixture)?.sequence ?? 0
        while !Task.isCancelled {
            if let command = readFixtureCommand(fixture), command.sequence > sequence {
                sequence = command.sequence
                await executeFixtureCommand(command, fixture: fixture)
            }
            writeFixtureStatus(fixture, sequence: sequence)
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private func readFixtureCommand(_ fixture: NativeMacPeerTwoAppProofApp.Configuration) -> ProofCommand? {
        guard let bytes = try? Data(contentsOf: fixture.command), bytes.count <= 8_192 else { return nil }
        return try? JSONDecoder().decode(ProofCommand.self, from: bytes)
    }

    private func executeFixtureCommand(_ command: ProofCommand, fixture: NativeMacPeerTwoAppProofApp.Configuration) async {
        switch command.action {
        case "workspace-enable": setEnabled(true)
        case "workspace-disable": setEnabled(false)
        case "begin-offer": makePairingCode()
        case "join-offer": if let code = command.text { joinPairing(code: code) }
        case "approve-comparison": confirmPairing()
        case "decline-comparison": cancelPairing()
        case "consent-on": enableDirect()
        case "ask": requestDirect()
        case "allow": approveDirect()
        case "decline": declineDirect()
        case "direct-off": disableDirect()
        case "web-approve": enableWebFallback()
        case "workspace-web-on": setFusionWeb(true)
        case "workspace-web-off": setFusionWeb(false)
        case "workspace-share":
            if let id = command.project.flatMap(UUID.init(uuidString:)), let allow = command.allow {
                setShared(allow, projectID: id)
            }
        case "resolve-interrupted-delivery": resolveInterruptedDelivery()
        case "workspace-settings":
            fixturePresentation = .init(destination: .settings)
        case "workspace-chat":
            if let id = command.thread, client?.chats.contains(where: { $0.threadID == id }) == true {
                fixturePresentation = .init(destination: .thread(id))
            }
        case "workspace-new":
            if let id = command.project, client?.projects.contains(where: { $0.projectID == id }) == true {
                fixturePresentation = .init(destination: .newChat(id))
            }
        case "workspace-capture": await captureFixtureWindow(command, fixture: fixture)
        case "unpair":
            if let target = unpairTarget { unpair(target) }
        case "stop": NSApp.terminate(nil)
        default: if isEnabled { _ = endpoint?.execute(command) }
        }
    }

    private func writeFixtureStatus(_ fixture: NativeMacPeerTwoAppProofApp.Configuration, sequence: Int) {
        struct Snapshot: Encodable {
            let sequence: Int
            let available: Bool
            let enabled: Bool
            let paired: Bool
            let hasClient: Bool
            let code: String?
            let words: [String]
            let direct: String?
            let usesHomeNetwork: Bool
            let usesFusionWeb: Bool
            let canResolveInterruptedDelivery: Bool
            let projects: [String: Bool]
            let status: String
            let error: String?
        }
        let projectShares = Dictionary(uniqueKeysWithValues: projects.map {
            ($0.id.uuidString.lowercased(), $0.isShared)
        })
        let snapshot = Snapshot(sequence: sequence, available: isAvailable, enabled: isEnabled, paired: isPaired, hasClient: client != nil,
            code: pairingCode, words: comparisonWords, direct: directState.map { String(describing: $0) },
            usesHomeNetwork: usesHomeNetwork, usesFusionWeb: usesFusionWeb,
            canResolveInterruptedDelivery: canResolveInterruptedDelivery, projects: projectShares, status: statusText, error: errorMessage)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let bytes = try? encoder.encode(snapshot), bytes != lastFixtureStatus else { return }
        let output = fixture.root.appendingPathComponent("\(fixture.role.rawValue)-workspace-status.json")
        if (try? bytes.write(to: output, options: .atomic)) != nil { lastFixtureStatus = bytes }
    }

    private func captureFixtureWindow(_ command: ProofCommand, fixture: NativeMacPeerTwoAppProofApp.Configuration) async {
        guard let mode = command.text, ["light", "dark"].contains(mode), let surface = command.project,
              ["workspace", "settings"].contains(surface) else { return }
        let window = NSApp.orderedWindows.first {
            $0.isVisible && ($0.title == FusionSettingsView.windowTitle) == (surface == "settings")
        }
        guard let window, let frame = window.contentView?.superview else {
            localError = "The requested test window is not open."
            return
        }
        let appearance = window.appearance
        let size = window.contentLayoutRect.size
        let dark = mode == "dark"
        fixtureColorScheme = dark ? .dark : .light
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        if surface == "settings" {
            window.setContentSize(NSSize(width: size.width, height: max(880, size.height)))
        }
        defer {
            if surface == "settings" { window.setContentSize(size) }
            fixtureColorScheme = nil
            window.appearance = appearance
        }
        try? await Task.sleep(for: .milliseconds(250))
        frame.layoutSubtreeIfNeeded()
        guard let bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return }
        frame.cacheDisplay(in: frame.bounds, to: bitmap)
        let file = fixture.root.appendingPathComponent("\(fixture.role.rawValue)-\(surface)-\(mode).png")
        try? bitmap.representation(using: .png, properties: [:])?.write(to: file, options: .atomic)
    }

    private func save(_ next: Preferences) throws {
        guard let storage else { throw NativeMacPeerRecoveryFailure.unavailable }
        let bytes = try JSONEncoder().encode(next)
        try storage.replace(bytes, expected: storedBytes)
        storedBytes = bytes
        preferences = next
    }
#endif

}
#endif
