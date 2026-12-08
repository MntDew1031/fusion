import Foundation
import Darwin
import FusionCore
import Observation
import XCTest
@testable import FusionMac

/// Drives automatic memory through the pane's public send and branch APIs. The
/// runtime is prepared-run only so a passing test cannot fall back to the legacy
/// event path or accidentally create a canonical execution for a summary.
struct AutomaticMemoryPreparation: Sendable {
    let request: NativeRuntimeGenerateRequest
    let hadToolHandler: Bool
    let hadSubscriptionBinding: Bool
    let hadWorkspaceBinding: Bool
}

final class AutomaticMemoryRuntime: NativeChatRuntime, @unchecked Sendable {
    private let lock = NSLock()
    private var probes: [AutomaticMemoryRunProbe]
    private let probeFactory: (@Sendable (NativeRuntimeGenerateRequest) -> AutomaticMemoryRunProbe)?
    private var captures: [AutomaticMemoryPreparation] = []
    private var legacyEvents = 0
    private var legacyCancels = 0

    init(probes: [AutomaticMemoryRunProbe]) { self.probes = probes; probeFactory = nil }
    init(probeFactory: @escaping @Sendable (NativeRuntimeGenerateRequest) -> AutomaticMemoryRunProbe) {
        probes = []; self.probeFactory = probeFactory
    }

    var preparations: [AutomaticMemoryPreparation] { lock.withLock { captures } }
    var prepareCount: Int { lock.withLock { captures.count } }
    var legacyEventCount: Int { lock.withLock { legacyEvents } }
    var legacyCancelCount: Int { lock.withLock { legacyCancels } }

    func supportsPreparedRuns(for request: NativeRuntimeGenerateRequest) -> Bool { true }

    func prepareRun(
        for request: NativeRuntimeGenerateRequest,
        toolHandler: NativeWorkspaceToolHandler?,
        subscriptionBinding: NativeSubscriptionRunBinding?,
        workspaceBinding: NativeWorkspaceRunBinding?
    ) throws -> NativePreparedRuntimeRun {
        let probe = try lock.withLock { () throws -> AutomaticMemoryRunProbe in
            let probe: AutomaticMemoryRunProbe
            if let probeFactory { probe = probeFactory(request) }
            else {
                guard !probes.isEmpty else { throw NativeRuntimeError.busy }
                probe = probes.removeFirst()
            }
            captures.append(AutomaticMemoryPreparation(
                request: request,
                hadToolHandler: toolHandler != nil,
                hadSubscriptionBinding: subscriptionBinding != nil,
                hadWorkspaceBinding: workspaceBinding != nil
            ))
            return probe
        }
        probe.capture(requestID: request.requestID)
        return probe.makePrepared(requestID: request.requestID)
    }

    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        lock.withLock { legacyEvents += 1 }
        return AsyncThrowingStream { $0.finish() }
    }

    func cancel(requestID: String) async {
        lock.withLock { legacyCancels += 1 }
    }
}

final class AutomaticMemoryRunProbe: @unchecked Sendable {
    let prepared = XCTestExpectation(description: "prepared runtime reservation captured")
    let started = XCTestExpectation(description: "prepared runtime event stream started")
    let cancelled = XCTestExpectation(description: "prepared runtime cancellation requested")
    let cleanupObserved = XCTestExpectation(description: "prepared runtime cleanup observed")
    let acknowledgmentAttempted = XCTestExpectation(description: "prepared cleanup acknowledgment attempted")

    private let lock = NSLock()
    private let events: [NativeRuntimeEvent]
    private let holdEvents: Bool
    private var cleanupState: NativeRuntimeCleanupState
    private var acknowledgmentAllowed: Bool
    private var capturedRequestID: String?
    private var continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation?
    private var wasCancelled = false
    private var cleanupHistory: [NativeRuntimeCleanupMode] = []
    private var acknowledgments = 0
    private var didFulfillCleanup = false
    private var didFulfillAcknowledgment = false
    private var didFulfillCancellation = false

    init(
        events: [NativeRuntimeEvent],
        holdEvents: Bool = false,
        cleanupState: NativeRuntimeCleanupState = .settled,
        acknowledgmentAllowed: Bool = true
    ) {
        self.events = events
        self.holdEvents = holdEvents
        self.cleanupState = cleanupState
        self.acknowledgmentAllowed = acknowledgmentAllowed
    }

    var cleanupModes: [NativeRuntimeCleanupMode] { lock.withLock { cleanupHistory } }
    var cancellationRequested: Bool { lock.withLock { wasCancelled } }
    var acknowledgmentCount: Int { lock.withLock { acknowledgments } }

    func capture(requestID: String) {
        lock.withLock { capturedRequestID = requestID }
        prepared.fulfill()
    }

    func makePrepared(requestID: String) -> NativePreparedRuntimeRun {
        NativePreparedRuntimeRun(
            requestID: requestID,
            start: { [self] in makeStream() },
            cancel: { [self] in requestCancellation() },
            cleanup: { [self] mode in observeCleanup(mode) },
            acknowledge: { [self] in acknowledgeCleanup() }
        )
    }

    func releaseEvents() {
        let stream = lock.withLock { () -> AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation? in
            let stream = continuation
            continuation = nil
            return stream
        }
        guard let stream else { return }
        events.forEach { stream.yield($0) }
        stream.finish()
    }

    func emit(_ event: NativeRuntimeEvent) {
        let stream = lock.withLock { continuation }
        stream?.yield(event)
    }

    func releaseFailure(_ error: Error) {
        let stream = lock.withLock { () -> AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation? in
            let stream = continuation
            continuation = nil
            return stream
        }
        stream?.finish(throwing: error)
    }

    func setCleanupState(_ state: NativeRuntimeCleanupState) {
        lock.withLock { cleanupState = state }
    }

    func allowAcknowledgment() {
        lock.withLock { acknowledgmentAllowed = true }
    }

    func forceSettlement() {
        let stream = lock.withLock { () -> AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation? in
            cleanupState = .settled
            acknowledgmentAllowed = true
            wasCancelled = true
            let stream = continuation
            continuation = nil
            return stream
        }
        stream?.finish(throwing: NativeRuntimeError.cancelled)
    }

    private func makeStream() -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        started.fulfill()
        return AsyncThrowingStream { stream in
            let action = lock.withLock { () -> Bool in
                if wasCancelled { return false }
                if holdEvents {
                    continuation = stream
                    return true
                }
                return false
            }
            guard action else {
                if lock.withLock({ wasCancelled }) {
                    stream.finish(throwing: NativeRuntimeError.cancelled)
                } else {
                    events.forEach { stream.yield($0) }
                    stream.finish()
                }
                return
            }
        }
    }

    private func requestCancellation() {
        let result = lock.withLock { () -> (AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation?, Bool) in
            guard !wasCancelled else { return (nil, false) }
            wasCancelled = true
            let stream = continuation
            continuation = nil
            if !didFulfillCancellation { didFulfillCancellation = true; return (stream, true) }
            return (stream, false)
        }
        if result.1 { cancelled.fulfill() }
        result.0?.finish(throwing: NativeRuntimeError.cancelled)
    }

    private func observeCleanup(_ mode: NativeRuntimeCleanupMode) -> NativeRuntimeCleanupState {
        let result = lock.withLock { () -> (NativeRuntimeCleanupState, Bool) in
            cleanupHistory.append(mode)
            let fulfill = !didFulfillCleanup
            didFulfillCleanup = true
            return (cleanupState, fulfill)
        }
        if result.1 { cleanupObserved.fulfill() }
        return result.0
    }

    private func acknowledgeCleanup() -> Bool {
        let result = lock.withLock { () -> (Bool, Bool) in
            acknowledgments += 1
            let fulfill = !didFulfillAcknowledgment
            didFulfillAcknowledgment = true
            return (acknowledgmentAllowed, fulfill)
        }
        if result.1 { acknowledgmentAttempted.fulfill() }
        return result.0
    }
}
