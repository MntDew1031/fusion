import Foundation

/// Strict field extraction for frames the shared reader has already decoded.
/// `NativeCodexProtocol.decode` validates envelope shape and drops request
/// params, so attribution reads them again here under the same bounded rules.
/// This never widens what the protocol admits; it only names the owner.
enum NativeCodexMultiplexedFrameFields {
    struct Identity: Equatable {
        let threadID: String?
        let turnID: String?
    }

    /// `thread/started` carries its identity at `params.thread.id` and
    /// `turn/started`/`turn/completed` theirs at `params.turn.id`; every other
    /// lifecycle frame uses `params.threadId` and optional `params.turnId`.
    static func identity(_ frame: Data) throws -> Identity {
        guard let object = try? JSONSerialization.jsonObject(with: frame) as? [String: Any] else {
            throw NativeCodexTransportError.malformedFrame
        }
        guard let params = object["params"] as? [String: Any] else { return Identity(threadID: nil, turnID: nil) }
        var thread = try wireID(params["threadId"])
        if thread == nil, let nested = params["thread"] as? [String: Any] {
            thread = try wireID(nested["id"])
        }
        var turn = try wireID(params["turnId"])
        if turn == nil, let nested = params["turn"] as? [String: Any] {
            turn = try wireID(nested["id"])
        }
        return Identity(threadID: thread, turnID: turn)
    }

    private static func wireID(_ value: Any?) throws -> String? {
        guard let value, !(value is NSNull) else { return nil }
        guard let id = value as? String, !id.isEmpty, id.utf8.count <= 256,
              !id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw NativeCodexTransportError.malformedFrame
        }
        return id
    }
}

/// One run's transport-side state, confined to the multiplexed transport actor.
/// It owns the existing strict text reducer, the bounded early-event queue and
/// the run's server-request ledger. It holds no task, lock, process or grant,
/// and a buffered event is never a publication.
struct NativeCodexMultiplexedRunBinding {
    typealias Run = NativeCodexMultiplexedRPCBudget.Run

    /// Proposed limits, stated for review. Early events are charged to the owner
    /// that will replay them, so one run cannot exhaust a sibling's allowance.
    static let maximumEarlyEvents = 32
    static let maximumEarlyEventBytes = 256 * 1_024
    /// One run's native call budget, reserved whole at admission. This is the
    /// same ceiling the workspace tool limits enforce, so a shared run can use
    /// its full allowance and a sibling can never consume what it has not spent.
    static let maximumServerRequestsPerRun = NativeWorkspaceToolLimits.maximumCalls
    /// Only lifecycle and telemetry kinds may precede their confirming response.
    /// Output items are deliberately excluded: an item before a confirmed turn
    /// cannot be attributed, and the reviewed plan holds publication until the
    /// start response confirms identity. Widening this set is a review decision.
    static let admittedEarlyMethods: Set<String> = [
        "thread/started", "turn/started", "warning",
        "thread/status/changed", "thread/settings/updated", "account/rateLimits/updated",
    ]

    let run: Run
    let id: UUID
    let model: String
    let reasoningEffort: String?
    private(set) var session: NativeCodexTextSession
    private(set) var early: [(method: String, frame: Data)] = []
    private(set) var earlyBytes = 0
    private(set) var serverRequestCount = 0
    /// Local Stop seals publication and native dispatch while the startup
    /// controller and writer joins stay owned by this run.
    var publicationSealed = false
    var terminalObserved = false
    /// Set when this run's created vendor thread has been unsubscribed. The
    /// reviewed no-start path requires any created thread to be resolved first.
    var threadResolved = false

    init(run: Run, id: UUID = UUID(), model: String, reasoningEffort: String? = nil, cwd: String? = nil) {
        self.run = run; self.id = id; self.model = model; self.reasoningEffort = reasoningEffort
        session = NativeCodexTextSession(id: id, model: model, reasoningEffort: reasoningEffort, cwd: cwd)
    }

    var threadConfirmed: Bool { session.threadID != nil }
    var turnConfirmed: Bool { session.turnID != nil }
    var threadID: String? { session.threadID }
    var turnID: String? { session.turnID }

    /// True when this frame must wait for the response that confirms its scope.
    /// Turn scope is anything naming a turn or reporting one; everything else
    /// that names a thread waits only for thread confirmation.
    func isEarly(method: String, identity: NativeCodexMultiplexedFrameFields.Identity) -> Bool {
        if method == "turn/started" || method == "turn/completed" || identity.turnID != nil {
            return !turnConfirmed
        }
        return !threadConfirmed
    }

    mutating func bufferEarly(method: String, frame: Data) throws {
        guard Self.admittedEarlyMethods.contains(method) else {
            throw NativeCodexTransportError.unexpectedResponse
        }
        guard early.count < Self.maximumEarlyEvents,
              earlyBytes <= Self.maximumEarlyEventBytes - frame.count else {
            throw NativeCodexTransportError.outputLimit
        }
        early.append((method: method, frame: frame)); earlyBytes += frame.count
    }

    /// Apply the thread response through the existing strict reducer. Shape,
    /// model, sandbox and root validation stay in that reducer unchanged.
    mutating func applyThreadResponse(_ value: Data) throws -> String {
        try session.startedThread(value)
        guard let thread = session.threadID else { throw NativeCodexTransportError.malformedFrame }
        return thread
    }

    mutating func applyTurnResponse(_ value: Data) throws -> String {
        try session.startedTurn(value)
        guard let turn = session.turnID else { throw NativeCodexTransportError.malformedFrame }
        return turn
    }

    /// Replay every retained event in wire order, then any event that is now in
    /// scope. Replay stops at the first reducer rejection and that failure is the
    /// caller's to classify; nothing is dropped silently.
    mutating func drainEarly() throws -> [NativeCodexTextEvent] {
        var events: [NativeCodexTextEvent] = [], retained: [(method: String, frame: Data)] = []
        var bytes = 0
        for entry in early {
            if isEarly(method: entry.method, identity: try NativeCodexMultiplexedFrameFields.identity(entry.frame)) {
                retained.append(entry); bytes += entry.frame.count
                continue
            }
            if let event = try session.receive(method: entry.method, frame: entry.frame) {
                events.append(event)
            }
        }
        early = retained; earlyBytes = bytes
        return events
    }

    mutating func receive(method: String, frame: Data) throws -> NativeCodexTextEvent? {
        try session.receive(method: method, frame: frame)
    }

    mutating func admitServerRequest() throws {
        guard serverRequestCount < Self.maximumServerRequestsPerRun else {
            throw NativeCodexTransportError.outputLimit
        }
        serverRequestCount += 1
    }
}
