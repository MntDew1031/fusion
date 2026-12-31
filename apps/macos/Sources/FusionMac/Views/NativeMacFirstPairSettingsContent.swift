#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
import Network
import SwiftUI

struct NativeMacFirstPairSettingsContent: View {
    let coordinator: NativeMacPeerFirstPair
    var allowWebPermission: (() -> Void)? = nil
    @State private var networks: [NativeMacPeerFirstPairView.NetworkChoice] = []

    var body: some View {
        NativeMacPeerFirstPairView(coordinator: coordinator, networks: networks,
                                   onDone: coordinator.finishSettingsPairing, allowWebPermission: allowWebPermission)
            .task {
                let monitor = NWPathMonitor()
                let paths = AsyncStream<[NWInterface]>(bufferingPolicy: .bufferingNewest(1)) { stream in
                    monitor.pathUpdateHandler = { path in stream.yield(path.availableInterfaces) }
                }
                monitor.start(queue: .init(label: "fusion.mac-peer.pairing-interfaces"))
                defer { monitor.cancel() }
                for await interfaces in paths {
                    networks = interfaces.compactMap { interface in
                        guard interface.type == .wifi || interface.type == .wiredEthernet,
                              !NativeMacPeerSocketBinding.addresses(on: interface.name).isEmpty else { return nil }
                        return .init(name: interface.type == .wifi ? "Wi-Fi" : "Ethernet",
                                     transport: .nearby(on: interface), identityName: interface.name)
                    }.sorted { $0.identityName < $1.identityName }
                }
            }
    }
}
#endif
