import Foundation
import Network
import OSLog

enum NativeLocalNetworkProbeResult: String, Sendable { case denied, ready, inconclusive, cancelled }

protocol NativeLocalNetworkProbeConnection: Sendable {
    func start(queue: DispatchQueue, update: @escaping @Sendable (NativeLocalNetworkProbeResult) -> Void)
    func cancel()
}

/// Payload-free TCP connectivity check. Catalog discovery uses the immediate
/// diagnostic result; generation may wait through transient privacy evaluation.
/// It never substitutes for a successful HTTP reply.
struct NativeLocalNetworkProbe: Sendable {
    typealias Factory = @Sendable (String, UInt16) -> any NativeLocalNetworkProbeConnection
    private let factory: Factory
    init(factory: @escaping Factory = { NativeNWProbeConnection(host: $0, port: $1) }) {
        self.factory = factory
    }
    func check(url: URL, waitForConnectivity: Bool = false) async -> NativeLocalNetworkProbeResult {
        guard !Task.isCancelled else { return .cancelled }
        // Revalidate at this boundary; direct callers cannot broaden probing.
        guard let canonical = try? NativeModelEndpoint.canonicalBaseURL(url.absoluteString, kind: .custom),
              let components = URLComponents(string: canonical), let rawHost = components.host,
              let port = UInt16(exactly: components.port ?? (components.scheme == "https" ? 443 : 80)) else {
            return .inconclusive
        }
        let host = rawHost.replacingOccurrences(of: "[", with: "").replacingOccurrences(of: "]", with: "")
        let operation = NativeProbeOperation(connection: factory(host, port), waitForConnectivity: waitForConnectivity)
        return await operation.run()
    }
}

private final class NativeNWProbeConnection: NativeLocalNetworkProbeConnection, @unchecked Sendable {
    private let connection: NWConnection
    init(host: String, port: UInt16) {
        connection = NWConnection(host: .init(host), port: .init(rawValue: port)!, using: .tcp)
    }
    func start(queue: DispatchQueue, update: @escaping @Sendable (NativeLocalNetworkProbeResult) -> Void) {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: update(.ready)
            case .waiting:
                if #available(macOS 15, *), self?.connection.currentPath?.unsatisfiedReason == .localNetworkDenied {
                    update(.denied)
                }
                // Other waiting states may resolve within the one-second bound.
            case .failed: update(.inconclusive)
            case .cancelled: update(.cancelled)
            default: break
            }
        }
        connection.start(queue: queue)
    }
    func cancel() { connection.stateUpdateHandler = nil; connection.cancel() }
}

/// All lifecycle state and connection calls are serialized on this queue.
/// Cancellation before continuation installation is remembered; every terminal
/// path cancels both the timer and the connection before resuming the caller.
private final class NativeProbeOperation: @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.obsidian-raven.fusion.mac.app", category: "ModelDiscovery")
    private let queue = DispatchQueue(label: "com.obsidian-raven.fusion.local-network-probe")
    private let connection: any NativeLocalNetworkProbeConnection
    private let waitForConnectivity: Bool
    private var continuation: CheckedContinuation<NativeLocalNetworkProbeResult, Never>?
    private var terminal: NativeLocalNetworkProbeResult?
    private var timeout: DispatchWorkItem?
    init(connection: any NativeLocalNetworkProbeConnection, waitForConnectivity: Bool) {
        self.connection = connection
        self.waitForConnectivity = waitForConnectivity
    }
    func run() async -> NativeLocalNetworkProbeResult {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async {
                    if let terminal = self.terminal { continuation.resume(returning: terminal); return }
                    self.continuation = continuation
                    let timeout = DispatchWorkItem { [weak self] in self?.finish(.inconclusive) }
                    self.timeout = timeout
                    self.queue.asyncAfter(deadline: .now() + 1, execute: timeout)
                    self.connection.start(queue: self.queue) { [weak self] result in
                        guard let self else { return }
                        self.queue.async {
                            // macOS may briefly deny a replaced binary while refreshing
                            // its UUID cache even when access is already allowed.
                            if self.waitForConnectivity && result == .denied { return }
                            self.finish(result)
                        }
                    }
                }
            }
        } onCancel: { self.queue.async { self.finish(.cancelled) } }
    }
    private func finish(_ result: NativeLocalNetworkProbeResult) {
        guard terminal == nil else { return }
        terminal = result
        timeout?.cancel(); timeout = nil
        connection.cancel()
        // Only a fixed enum, never an endpoint, credential, or provider content.
        Self.logger.notice("Local-network probe; result=\(result.rawValue, privacy: .public)")
        let continuation = self.continuation; self.continuation = nil
        continuation?.resume(returning: result)
    }
}
