#if DEBUG && !FUSION_RELEASE_BUILD
import Darwin
import Foundation
import Network
import SwiftUI

/// Storage for the explicitly provisioned Debug Settings flow.
@MainActor
enum NativeMacPeerFirstPairQA {
    static func prepare(profileRoot: URL, installation: UUID) throws -> NativeMacPeerFirstPair {
        let root = try NativeChatFolderIO.parent(profileRoot, create: false)
        defer { Darwin.close(root) }
        for component in ["nearby-pair-profile", "nearby-pair-witness", "nearby-pair-anchor"] {
            let descriptor = try NativeChatFolderIO.directory(root, component, create: true)
            Darwin.close(descriptor)
        }
        let witness = try NativeMacPeerProtectedWitness(
            directory: profileRoot.appendingPathComponent("nearby-pair-witness"), installation: installation,
            keyStorage: ProofFileStorage(directory: profileRoot.appendingPathComponent("nearby-pair-anchor")))
        let recovery = NativeMacPeerRecoveryStore(installation: installation,
            profile: try ProofFileStorage(directory: profileRoot.appendingPathComponent("nearby-pair-profile")), witness: witness)
        let coordinator = NativeMacPeerFirstPair(recovery: recovery)
        try coordinator.readSavedPair()
        return coordinator
    }
}

struct NativeMacFirstPairSettingsSection<Content: View>: View {
    @Binding var enabled: Bool
    var available = true
    @ViewBuilder var content: () -> Content

    var body: some View {
        Section("Linked Macs") { rows }
    }

    @ViewBuilder var rows: some View {
        Toggle("Allow linked Macs", isOn: $enabled)
            .disabled(!available)
            .accessibilityIdentifier("settings.linkedMacs.allow")
        if enabled { content() }
    }
}

#endif
