#if DEBUG && !FUSION_RELEASE_BUILD
import Foundation
import FusionCore
import Network

/// An explicitly provisioned development profile and saved pair. The caller
/// owns the selected interface, the account lifetime, and the installation
/// credential. Ordinary workspaces have no such provisioning.
@MainActor
struct NativeMacPeerNearbyProvisioning {
    let profileID: LocalProfileID
    let binding: NativeDeviceLinkBinding
    let interface: NWInterface
    let installation: UUID
    let profile: any NativeDeviceLinkSecretStorage
    let profileBackupRoot: URL
    let witnessDirectory: URL
    let installationKey: any NativeDeviceLinkSecretStorage
    let web: NativeMacPeerWebFallbackClient?

    private let preferredOffer = NativeMacPeerNearbyDiscovery.Preference()

    var transport: NativeMacPeerDirectTransport { .nearby(on: interface) }

    func open(allowWeb: Bool, isCurrent: @escaping @MainActor () -> Bool) async throws
        -> (relay: NativeMacPeerLocalBootstrap, recovery: NativeMacPeerRecoveryStore) {
        guard isCurrent(), profileBackupRoot.isFileURL, witnessDirectory.isFileURL else {
            throw NativeMacPeerRecoveryFailure.unavailable
        }
        let backup = profileBackupRoot.resolvingSymlinksInPath().standardizedFileURL.path
        let witnessPath = witnessDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        guard backup != "/", witnessPath != "/", backup != witnessPath, !witnessPath.hasPrefix(backup + "/"),
              !backup.hasPrefix(witnessPath + "/") else { throw NativeMacPeerRecoveryFailure.copied }
        let witness = try NativeMacPeerProtectedWitness(directory: witnessDirectory, installation: installation,
                                                         keyStorage: installationKey)
        let recovery = NativeMacPeerRecoveryStore(installation: installation, profile: profile, witness: witness)
        let saved = try recovery.load(binding: binding)
        if saved.homeNetworkAllowed == true {
            do {
                switch saved.pairRole {
                case .host:
                    let endpoint = try await NativeMacPeerLocalBootstrap.hostSavedPair(binding: binding,
                        recovery: recovery, transport: transport, isCurrent: isCurrent)
                    return (endpoint.relay, recovery)
                case .guest:
                    let relay = try await NativeMacPeerLocalBootstrap.discoverSavedPair(binding: binding,
                        recovery: recovery, on: interface, preference: preferredOffer, isCurrent: isCurrent)
                    return (relay, recovery)
                case nil:
                    throw NativeMacPeerRecoveryFailure.unavailable
                }
            } catch {
                try Task.checkCancellation()
                guard isCurrent() else { throw CancellationError() }
                // The existing Web client still verifies both approvals and
                // reachability. This branch grants no fallback authority.
                let current = try recovery.load(binding: binding)
                guard current.paired == saved.paired, allowWeb, web != nil,
                      current.fusionWebAllowed == true, current.webEnrollment == .active else { throw error }
            }
        }
        let current = try recovery.load(binding: binding)
        guard isCurrent(), current.paired == saved.paired, allowWeb, web != nil,
              current.fusionWebAllowed == true, current.webEnrollment == .active else {
            throw NativeMacPeerRecoveryFailure.unavailable
        }
        return (NativeMacPeerLocalBootstrap.withoutLocalCarrier(binding: binding), recovery)
    }
}
#endif
