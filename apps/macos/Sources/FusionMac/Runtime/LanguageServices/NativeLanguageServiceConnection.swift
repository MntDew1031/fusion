import Foundation
import FusionLanguageServiceProtocol

/// One already-owned helper connection. This does not mint a project grant or
/// launch a process. The native launcher/document owner must retain and validate
/// authority, capture editor text, and validate source-relative result ranges.
final class NativeLanguageServiceConnection: @unchecked Sendable {
    enum Phase: Sendable, Equatable { case initializing, ready, stopping, incomplete, ownershipUnknown, settled }
    enum Failure: Error, Sendable, Equatable {
        case unavailable, invalidCommand, backpressure, protocolViolation, requestTimedOut
        case transportFailed, unexpectedExit, closed, cancelled
    }
    struct Limits: Sendable {
        var initializationTimeout: Duration = .seconds(30)
        var requestTimeout: Duration = .seconds(60)
        var shutdownTimeout: Duration = .seconds(3)
        var slots = 8
        /// Serialized sizes conservatively account retained request/reply data;
        /// decoded objects have separate bounded schema counts/string lengths.
        var retainedBytes = 32 * 1024 * 1024
        static let production = Self()
        var valid: Bool {
            initializationTimeout > .zero && initializationTimeout <= Self.production.initializationTimeout &&
            requestTimeout > .zero && requestTimeout <= Self.production.requestTimeout &&
            shutdownTimeout > .zero && shutdownTimeout <= Self.production.shutdownTimeout && (1...8).contains(slots) &&
            (1...Self.production.retainedBytes).contains(retainedBytes)
        }
    }
    struct Command: Sendable {
        let method: FusionLanguageServiceRequest.Method
        var documentID: UUID?
        var revision: UInt64?
        var relativePath: String?
        var text: String?
        var offset: Int?
    }
    enum Outcome: Sendable {
        case reply(FusionLanguageServiceResponse)
        case failed(Failure)
    }
    struct Snapshot: Sendable {
        let generation: UUID
        let stateRevision: UInt64
        let phase: Phase
        let failure: Failure?
        let pendingRequests: Int
        let retiredRequests: Int
        let bufferedResults: Int
        let retainedBytes: Int
        let transport: NativeOwnedDuplexProcess.Snapshot
    }
    private struct Pending {
        let request: FusionLanguageServiceRequest
        let deadline: ContinuousClock.Instant
        let internalRequest: Bool
        let encodedBytes: Int
        var retired = false
    }
    private struct Header: Decodable { let id: UInt64 }
    private let process: NativeOwnedDuplexProcess
    private let generation: UUID
    private let limits: Limits
    private let queue = DispatchQueue(label: "Fusion.LanguageServiceConnection")
    private var timer: DispatchSourceTimer?
    private var phase = Phase.initializing
    private var failure: Failure?
    private var stateRevision: UInt64 = 1
    private var nextID: UInt64 = 1
    private var pending: [UInt64: Pending] = [:]
    private var results: [UInt64: Outcome] = [:]
    private var resultBytes: [UInt64: Int] = [:]
    private var retainedBytes: Int {
        pending.values.reduce(0) { $0 + $1.encodedBytes } + resultBytes.values.reduce(0, +)
    }
    private var shutdownDeadline: ContinuousClock.Instant?
    private var shutdownIssued = false, shutdownAcknowledged = false

    /// The caller retains its process if configuration is invalid. A valid
    /// connection immediately becomes a retained supervisor of this exact owner.
    init(process: NativeOwnedDuplexProcess, generation: UUID = UUID(), limits: Limits = .production) throws {
        guard limits.valid else { throw Failure.invalidCommand }
        self.process = process; self.generation = generation; self.limits = limits
        queue.async { [self] in begin() }
    }
    var snapshot: Snapshot {
        queue.sync {
            Snapshot(generation: generation, stateRevision: stateRevision, phase: phase, failure: failure,
                pendingRequests: pending.count, retiredRequests: pending.values.filter(\.retired).count,
                bufferedResults: results.count, retainedBytes: retainedBytes, transport: process.snapshot)
        }
    }
    func retainsLifetime<T: AnyObject & Sendable>(_ expected: T) -> Bool { process.retainsLifetime(expected) }

    /// No hidden async submission queue. The document layer coalesces edits before
    /// admission. Retired requests still occupy a slot until their reply drains.
    func submit(_ command: Command) throws -> UInt64 {
        try queue.sync {
            guard phase == .ready, failure == nil else { throw Failure.unavailable }
            guard command.method != .initialize, command.method != .shutdown, command.method != .cancel else {
                throw Failure.invalidCommand
            }
            guard pending.count + results.count < limits.slots else { fail(.backpressure); throw Failure.backpressure }
            do {
                return try issue(command, deadline: .now.advanced(by: limits.requestTimeout), internalRequest: false)
            } catch let error as Failure {
                if error != .invalidCommand { fail(error) }
                throw error
            } catch { fail(.transportFailed); throw Failure.transportFailed }
        }
    }
    func takeResult(_ id: UInt64) -> Outcome? {
        queue.sync {
            guard let result = results.removeValue(forKey: id) else { return nil }
            resultBytes.removeValue(forKey: id)
            changed(); return result
        }
    }
    /// Logical retirement only. SourceKit's synchronous backend cannot promise
    /// cancellation. A late known reply is validated then discarded, without
    /// restarting the helper. Unknown/duplicate replies still fail the channel.
    @discardableResult func retire(_ id: UInt64) -> Bool {
        queue.sync {
            guard var value = pending[id], !value.internalRequest,
                  value.request.method == .completion || value.request.method == .diagnostics else { return false }
            value.retired = true; pending[id] = value; changed(); return true
        }
    }
    /// Freeze admission, drain existing requests without publishing them, send
    /// shutdown once, then await actual process+pipe settlement. Repeated calls
    /// cannot extend the original shutdown deadline.
    func shutdown() {
        queue.sync {
            guard phase == .ready || phase == .initializing, failure == nil else { return }
            phase = .stopping; changed()
            shutdownDeadline = .now.advanced(by: limits.shutdownTimeout)
            invalidateResults(.closed)
            for (id, var value) in pending where !value.internalRequest {
                if !value.retired { results[id] = .failed(.closed) }
                value.retired = true; pending[id] = value
            }
            evaluate()
        }
    }
    func cancel() { queue.sync { if phase != .settled { fail(.cancelled); evaluate() } } }

    private func begin() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [self] in evaluate() } // Keeps unknown/unsettled ownership retained.
        timer.schedule(deadline: .now(), repeating: .milliseconds(20))
        self.timer = timer; timer.resume()
        do { _ = try issue(.init(method: .initialize), deadline: .now.advanced(by: limits.initializationTimeout), internalRequest: true) }
        catch { fail(.transportFailed) }
        evaluate()
    }
    private func issue(_ command: Command, deadline: ContinuousClock.Instant, internalRequest: Bool) throws -> UInt64 {
        guard nextID < UInt64.max else { throw Failure.protocolViolation }
        guard (command.text?.utf8.count ?? 0) <= FusionLanguageServiceRequest.maximumTextUTF8Bytes,
              (command.relativePath?.utf8.count ?? 0) <= 4096 else { throw Failure.invalidCommand }
        var object: [String: Any] = ["version": 1, "generation": generation.uuidString,
                                    "id": nextID, "method": command.method.rawValue]
        if let value = command.documentID { object["documentID"] = value.uuidString }
        if let value = command.revision { object["revision"] = value }
        if let value = command.relativePath { object["relativePath"] = value }
        if let value = command.text { object["text"] = value }
        if let value = command.offset { object["offset"] = value }
        let data: Data, request: FusionLanguageServiceRequest
        do {
            data = try JSONSerialization.data(withJSONObject: object)
            request = try FusionLanguageServiceRequest.decode(data)
        } catch { throw Failure.invalidCommand }
        guard data.count <= limits.retainedBytes - retainedBytes else { throw Failure.backpressure }
        try process.send(data)
        nextID += 1
        pending[request.id] = Pending(request: request, deadline: deadline, internalRequest: internalRequest, encodedBytes: data.count)
        changed(); return request.id
    }
    private func evaluate() {
        guard phase != .settled else { return }
        if failure == nil {
            for _ in 0..<limits.slots {
                guard let frame = process.takeNextFrame() else { break }
                do { try receive(frame) }
                catch let error as Failure { fail(error); break }
                catch { fail(.protocolViolation); break }
            }
            if failure == nil, pending.values.contains(where: { .now >= $0.deadline }) { fail(.requestTimedOut) }
            if failure == nil, let deadline = shutdownDeadline {
                if .now >= deadline { fail(.requestTimedOut) }
                else if pending.isEmpty, !shutdownIssued {
                    do {
                        _ = try issue(.init(method: .shutdown), deadline: deadline, internalRequest: true)
                        shutdownIssued = true; changed()
                    } catch { fail(.transportFailed) }
                }
            }
        }
        let transport = process.snapshot
        if failure == nil, let reason = transport.termination {
            if reason != .exited { fail(.transportFailed) }
            // A reaped child can still have its final acknowledgement in the
            // pipe or transport queue. Do not race that last frame with waitid.
            else if transport.stdoutEOF, transport.queuedInputFrames == 0, !shutdownAcknowledged { fail(.unexpectedExit) }
        }
        let observed = process.snapshot
        if observed.cleanup == .settled, failure != nil || observed.queuedInputFrames == 0 {
            phase = .settled; changed()
            timer?.setEventHandler {}; timer?.cancel(); timer = nil
        } else if observed.cleanup == .ownershipUnknown {
            if phase != .ownershipUnknown { phase = .ownershipUnknown; changed() }
            timer?.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1))
        } else if observed.cleanup == .incomplete {
            if phase != .incomplete { phase = .incomplete; changed() }
            timer?.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1))
        }
    }
    private func receive(_ data: Data) throws {
        let header = try JSONDecoder().decode(Header.self, from: data)
        guard let entry = pending[header.id] else { throw Failure.protocolViolation }
        guard .now < entry.deadline else { throw Failure.requestTimedOut }
        let reply = try FusionLanguageServiceResponse.decode(data, for: entry.request)
        guard .now < entry.deadline else { throw Failure.requestTimedOut }
        if !entry.internalRequest, !entry.retired {
            guard data.count <= limits.retainedBytes - retainedBytes + entry.encodedBytes else { throw Failure.backpressure }
        }
        pending.removeValue(forKey: header.id); changed()
        if entry.internalRequest {
            guard reply.status == .ok else { throw Failure.protocolViolation }
            if entry.request.method == .initialize {
                if phase == .initializing { phase = .ready; changed() }
            } else if entry.request.method == .shutdown {
                shutdownAcknowledged = true; changed()
            }
        } else if !entry.retired {
            resultBytes[header.id] = data.count
            results[header.id] = .reply(reply); changed()
        }
    }
    private func fail(_ reason: Failure) {
        guard failure == nil, phase != .settled else { return }
        failure = reason; phase = .stopping; changed()
        invalidateResults(reason)
        for (id, entry) in pending where !entry.internalRequest && !entry.retired { results[id] = .failed(reason) }
        pending.removeAll()
        process.cancel()
    }
    private func invalidateResults(_ reason: Failure) {
        for id in results.keys { results[id] = .failed(reason) }
        resultBytes.removeAll()
    }
    private func changed() { stateRevision += 1 }
}
