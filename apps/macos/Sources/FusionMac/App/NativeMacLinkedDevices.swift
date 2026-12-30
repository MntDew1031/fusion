#if DEBUG && !FUSION_RELEASE_BUILD
import AppKit
import Foundation
import FusionCore
import Observation
import SwiftUI

extension EnvironmentValues {
    @Entry var macLinks: NativeMacLinkedDevices? = nil
}

/// App-owned settings and lifetime. This local preview runs only with the
/// checked fixture carrier. It never uses the phone host or its credentials.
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

    private struct Preferences: Codable, Equatable {
        var enabled = false
    }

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
    private let fixture: NativeMacPeerTwoAppProofApp.Configuration?
    private var scope: Scope?
    private var preferences = Preferences()
    private var endpoint: NativeMacPeerTwoAppEndpoint?
    @ObservationIgnored private var storage: (any NativeDeviceLinkSecretStorage)?
    @ObservationIgnored private var storedBytes: Data?
    @ObservationIgnored private var activation: Task<Void, Never>?
    private(set) var generation = UUID()
    private(set) var isEnabled = false
    private var localError: String?

    init() { fixture = Self.workspaceFixture }

    var isAvailable: Bool { fixture != nil && storage != nil }
    var isPaired: Bool { isEnabled && endpoint?.isLinked == true }
    var canCreatePairingCode: Bool { isEnabled && endpoint?.canBeginOffer == true }
    var canJoinPairing: Bool { isEnabled && endpoint?.canJoin == true }
    var pairingCode: String? { isEnabled ? endpoint?.offerCode : nil }
    var comparisonWords: [String] { isEnabled ? endpoint?.comparisonWords ?? [] : [] }
    var peerName: String? { isPaired ? endpoint?.configuration.peerName : nil }
    var directState: NativeMacPeerDirectConsent.State? { isPaired ? endpoint?.consent?.state : nil }
    var canEnableDirect: Bool { isPaired && endpoint?.consent?.isEnabled == false }
    var canEnableWeb: Bool { isPaired && !homeNetworkApprovedByPairing && endpoint?.canApproveWeb == true }
    var canManageSavedWebPause: Bool { isEnabled && endpoint?.canManageSavedWebPause == true }
    private var canChangeFusionWebChoice: Bool { isPaired || canManageSavedWebPause }
    var usesFusionWeb: Bool { canChangeFusionWebChoice && endpoint?.savedFusionWebChoice == true }
    var hasUnconfirmedWebPause: Bool { canChangeFusionWebChoice && endpoint?.webState == .offUnconfirmed }
    var webPausedByPeer: Bool { canChangeFusionWebChoice && endpoint?.webState == .pausedByOtherMac }
    var canResumeWebLocally: Bool { canChangeFusionWebChoice && endpoint?.webState == .pausedOnThisMac }
    var homeNetworkApprovedByPairing: Bool { isPaired && endpoint?.consent?.approvedByPairing == true }
    var usesHomeNetwork: Bool {
        guard isPaired, let endpoint else { return false }
        return endpoint.savedHomeNetworkChoice ?? (endpoint.consent?.isEnabled == true)
    }
    var errorMessage: String? { localError ?? endpoint?.problem }
    var canResolveInterruptedDelivery: Bool { endpoint?.chatSession?.canResolveInterruptedDelivery == true }
    var statusText: String {
        guard isEnabled else { return "Off" }
        if homeNetworkApprovedByPairing {
            if directState == .connected { return "Connected on your network" }
            if webPausedByPeer { return "Paused by the other Mac" }
            if client?.connection == .online, endpoint?.webState == .active { return "Connected through Fusion Web" }
            return "Offline"
        }
        if webPausedByPeer && directState != .connected { return "Paused by the other Mac" }
        if canManageSavedWebPause { return "Offline" }
        if let client, client.connection == .online { return "Connected" }
        return endpoint?.status ?? "Opening linked Macs…"
    }

    var client: NativeMacLinkedChatClient? {
        guard isPaired, let client = endpoint?.chatSession?.client, client.connection != .revoked else { return nil }
        return client
    }

    var projects: [Project] {
        guard isPaired, let endpoint else { return [] }
        return endpoint.workspaceProjects.compactMap { project in
            guard let id = UUID(uuidString: project.id) else { return nil }
            return .init(id: id, title: project.name,
                         isShared: endpoint.workspaceSharedIDs.contains(id))
        }
    }

    func bind(_ newScope: Scope) {
        guard newScope != scope else { return }
        stopTransport()
        scope = newScope
        storage = nil
        storedBytes = nil
        preferences = .init()
        localError = nil
        // The explicitly provisioned QA connection is isolated from the normal
        // account store. Account changes close it before another scope can act.
        guard let fixture, let profile = newScope.profile, newScope.credential == nil else { return }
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
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled, let fixture, let profile = scope?.profile, isAvailable else { return }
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
    }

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

    func setShared(_ shared: Bool, projectID: UUID) {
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
    }

    func unpair() {
        guard canChangeFusionWebChoice, let endpoint else { return }
        generation = UUID()
        endpoint.unpair()
    }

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
            localError = allowed ? "Couldn’t turn on the home network. Try again."
                : "The home network is paused. Turn it off again to save that choice."
        }
    }

    func setFusionWeb(_ allowed: Bool) {
        guard canChangeFusionWebChoice, let endpoint else { return }
        do {
            try endpoint.setWorkspaceFusionWeb(allowed)
            localError = nil
        } catch {
            localError = allowed ? "Couldn’t turn on Fusion Web. Try again."
                : "Fusion Web is paused on this Mac. Turn it off again to save that choice."
        }
    }

    func retryFusionWebPause() async {
        guard hasUnconfirmedWebPause, let endpoint else { return }
        do {
            try await endpoint.retryWorkspaceFusionWebPause()
            if self.endpoint === endpoint { localError = nil }
        } catch {
            if self.endpoint === endpoint, hasUnconfirmedWebPause {
                localError = "Fusion Web is off on this Mac. The Web pause hasn’t been confirmed. Try again."
            }
        }
    }

    func requestDirect() { if isPaired { endpoint?.consent?.ask() } }
    func approveDirect() { if isPaired { endpoint?.consent?.allow() } }
    func declineDirect() { if isPaired { endpoint?.consent?.decline() } }
    func disableDirect() { setHomeNetwork(false) }
    func enableWebFallback() { if canEnableWeb { endpoint?.approveWeb() } }

    func resolveInterruptedDelivery() {
        guard canResolveInterruptedDelivery, let session = endpoint?.chatSession else { return }
        do {
            try session.resolveInterruptedDelivery()
            localError = nil
        } catch {
            localError = "The last delivery still couldn’t be confirmed. Try refreshing again."
        }
    }

    private func activate(_ configuration: NativeMacPeerTwoAppProofApp.Configuration, profile: LocalProfileID) {
        guard endpoint == nil else { return }
        let endpoint = NativeMacPeerTwoAppEndpoint(configuration: configuration, headless: true)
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

    func finish() { stopTransport() }

    private func stopTransport() {
        isEnabled = false
        generation = UUID()
        activation?.cancel()
        activation = nil
        let running = endpoint
        endpoint = nil
        running?.stop()
    }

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
        case "unpair": unpair()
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
}
#endif
