#if DEBUG && !FUSION_RELEASE_BUILD
import Foundation
import Network

/// Disposable localhost transport. The peer session above this layer checks
/// identity and mutual consent before exchanging application frames.
@MainActor
final class NativeMacPeerLoopbackSocket {
    private static let maximumPacketBytes = 100 * 1024
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "fusion.mac-peer.loopback.connection")
    private var ready: CheckedContinuation<Void, Error>?
    private var pending: [UUID: () -> Void] = [:]
    private var closed = false
    private var reading = false

    fileprivate init(connection: NWConnection) {
        self.connection = connection
    }

    deinit { connection.cancel() }

    var isOpen: Bool { !closed }

    static func connect(port: UInt16) async throws -> NativeMacPeerLoopbackSocket {
        guard let port = NWEndpoint.Port(rawValue: port), port.rawValue != 0 else {
            throw NativeMacPeerLoopbackError.invalidPort
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let socket = NativeMacPeerLoopbackSocket(
            connection: NWConnection(host: "127.0.0.1", port: port, using: parameters)
        )
        try await socket.start()
        return socket
    }

    fileprivate func start() async throws {
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard !closed else {
                    continuation.resume(throwing: NativeMacPeerLoopbackError.closed)
                    return
                }
                ready = continuation
                connection.stateUpdateHandler = { [weak self] state in
                    Task { @MainActor [weak self] in self?.handle(state) }
                }
                connection.start(queue: queue)
            }
        } onCancel: {
            Task { @MainActor in self.close() }
        }
        try Task.checkCancellation()
    }

    private func handle(_ state: NWConnection.State) {
        guard !closed else { return }
        switch state {
        case .ready:
            ready?.resume()
            ready = nil
        case .waiting(let error), .failed(let error):
            ready?.resume(throwing: error)
            ready = nil
            close()
        case .cancelled:
            close()
        default:
            break
        }
    }

    /// One NW send carries the entire frame; concurrent calls keep send order.
    func send(_ packet: Data) async throws {
        guard packet.count <= Self.maximumPacketBytes else {
            throw NativeMacPeerLoopbackError.packetTooLarge
        }
        try Task.checkCancellation()
        var length = UInt32(packet.count).bigEndian
        var frame = withUnsafeBytes(of: &length) { Data($0) }
        frame.append(packet)
        let serializedFrame = frame
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    guard !closed else {
                        continuation.resume(throwing: NativeMacPeerLoopbackError.closed)
                        return
                    }
                    let id = UUID()
                    pending[id] = { continuation.resume(throwing: NativeMacPeerLoopbackError.closed) }
                    connection.send(content: serializedFrame, completion: .contentProcessed { [weak self] error in
                        Task { @MainActor [weak self] in
                            self?.finish(id, continuation: continuation, result: error.map { .failure($0) } ?? .success(()))
                        }
                    })
                }
            } onCancel: {
                Task { @MainActor in self.close() }
            }
            try Task.checkCancellation()
        } catch {
            close()
            throw error
        }
    }

    /// A clean EOF between frames returns nil. Partial frames fail closed.
    func receive() async throws -> Data? {
        guard !reading else { throw NativeMacPeerLoopbackError.concurrentReceive }
        try Task.checkCancellation()
        reading = true
        defer { reading = false }
        do {
            guard let prefix = try await readExactly(4, allowEOF: true) else {
                close()
                return nil
            }
            let length = prefix.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            guard length <= Self.maximumPacketBytes else {
                throw NativeMacPeerLoopbackError.packetTooLarge
            }
            let body = try await readExactly(Int(length), allowEOF: false)
            try Task.checkCancellation()
            return body
        } catch {
            close()
            throw error
        }
    }

    private func readExactly(_ count: Int, allowEOF: Bool) async throws -> Data? {
        if count == 0 { return Data() }
        var accumulated = Data()
        while accumulated.count < count {
            let (chunk, complete) = try await receiveChunk(maximumLength: count - accumulated.count)
            accumulated.append(chunk)
            if complete {
                if allowEOF && accumulated.isEmpty { return nil }
                if accumulated.count < count { throw NativeMacPeerLoopbackError.truncatedFrame }
            }
            if chunk.isEmpty && !complete { throw NativeMacPeerLoopbackError.emptyRead }
        }
        return accumulated
    }

    private func receiveChunk(maximumLength: Int) async throws -> (Data, Bool) {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, Bool), Error>) in
                guard !closed else {
                    continuation.resume(throwing: NativeMacPeerLoopbackError.closed)
                    return
                }
                let id = UUID()
                pending[id] = { continuation.resume(throwing: NativeMacPeerLoopbackError.closed) }
                connection.receive(minimumIncompleteLength: 1, maximumLength: maximumLength) { [weak self] bytes, _, complete, error in
                    Task { @MainActor [weak self] in
                        let result: Result<(Data, Bool), Error> = error.map { .failure($0) } ?? .success((bytes ?? Data(), complete))
                        self?.finish(id, continuation: continuation, result: result)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in self.close() }
        }
    }

    private func finish<Value>(
        _ id: UUID,
        continuation: CheckedContinuation<Value, Error>,
        result: Result<Value, Error>
    ) {
        guard pending.removeValue(forKey: id) != nil else { return }
        continuation.resume(with: result)
    }

    func close() {
        guard !closed else { return }
        closed = true
        connection.cancel()
        ready?.resume(throwing: NativeMacPeerLoopbackError.closed)
        ready = nil
        let waiting = Array(pending.values)
        pending.removeAll()
        waiting.forEach { $0() }
    }
}

@MainActor
final class NativeMacPeerLoopbackListener {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "fusion.mac-peer.loopback.listener")
    private var ready: CheckedContinuation<Void, Error>?
    private var waiting: CheckedContinuation<NWConnection, Error>?
    private var buffered: NWConnection?
    private var pendingSocket: NativeMacPeerLoopbackSocket?
    private var closed = false
    private var accepting = false
    private(set) var port: UInt16 = 0

    private init(listener: NWListener) { self.listener = listener }
    deinit { listener.cancel() }

    static func start() async throws -> NativeMacPeerLoopbackListener {
        try Task.checkCancellation()
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let result = NativeMacPeerLoopbackListener(listener: listener)
        try await result.start()
        return result
    }

    private func start() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard !closed else {
                    continuation.resume(throwing: NativeMacPeerLoopbackError.closed)
                    return
                }
                ready = continuation
                listener.stateUpdateHandler = { [weak self] state in
                    Task { @MainActor [weak self] in self?.handle(state) }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    Task { @MainActor [weak self] in self?.handle(connection) ?? connection.cancel() }
                }
                listener.start(queue: queue)
            }
        } onCancel: {
            Task { @MainActor in self.close() }
        }
        try Task.checkCancellation()
    }

    private func handle(_ state: NWListener.State) {
        guard !closed else { return }
        switch state {
        case .ready:
            guard let boundPort = listener.port?.rawValue, boundPort != 0 else {
                ready?.resume(throwing: NativeMacPeerLoopbackError.invalidEndpoint)
                ready = nil
                close()
                return
            }
            port = boundPort
            ready?.resume()
            ready = nil
        case .waiting(let error), .failed(let error):
            ready?.resume(throwing: error)
            ready = nil
            close()
        case .cancelled:
            close()
        default:
            break
        }
    }

    private func handle(_ connection: NWConnection) {
        guard !closed else {
            connection.cancel()
            return
        }
        guard case .hostPort(let host, _) = connection.endpoint, host == "127.0.0.1" else {
            connection.cancel()
            return
        }
        if let waiting {
            self.waiting = nil
            waiting.resume(returning: connection)
        } else if buffered == nil {
            buffered = connection
        } else {
            connection.cancel()
        }
    }

    func accept() async throws -> NativeMacPeerLoopbackSocket {
        guard !accepting else { throw NativeMacPeerLoopbackError.concurrentAccept }
        try Task.checkCancellation()
        accepting = true
        defer { accepting = false }
        return try await withTaskCancellationHandler {
            let connection = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<NWConnection, Error>) in
                guard !closed, waiting == nil else {
                    continuation.resume(throwing: NativeMacPeerLoopbackError.closed)
                    return
                }
                if let buffered {
                    self.buffered = nil
                    continuation.resume(returning: buffered)
                } else {
                    waiting = continuation
                }
            }
            let socket = NativeMacPeerLoopbackSocket(connection: connection)
            guard !closed else {
                socket.close()
                throw NativeMacPeerLoopbackError.closed
            }
            pendingSocket = socket
            defer { pendingSocket = nil }
            try await socket.start()
            guard !closed else {
                socket.close()
                throw NativeMacPeerLoopbackError.closed
            }
            return socket
        } onCancel: {
            Task { @MainActor in self.close() }
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        listener.cancel()
        buffered?.cancel()
        buffered = nil
        pendingSocket?.close()
        pendingSocket = nil
        ready?.resume(throwing: NativeMacPeerLoopbackError.closed)
        ready = nil
        waiting?.resume(throwing: NativeMacPeerLoopbackError.closed)
        waiting = nil
    }
}

private enum NativeMacPeerLoopbackError: Error {
    case closed
    case invalidPort
    case invalidEndpoint
    case packetTooLarge
    case truncatedFrame
    case concurrentReceive
    case concurrentAccept
    case emptyRead
}
#endif
