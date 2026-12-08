import Foundation

/// Actor-confined identity bookkeeping for one original connection. The transport
/// validates frame shapes and exact RPC ownership before supplying response IDs.
/// A route is not native authority or a cleanup receipt. No event buffering or I/O
/// lives here; the frame pump must apply binding effects before its next frame.
final class NativeCodexMultiplexedBindings {
    typealias Run = NativeCodexMultiplexedRPCBudget.Run
    struct Route {
        let run: Run
        let threadID: String
        let turnID: String?
        let confirmed: Bool
        let sealed: Bool
    }
    private struct Entry {
        let run: Run
        var thread: String?
        var threadConfirmed = false
        var turn: String?
        var turnRequested = false
        var turnConfirmed = false
        var sealed = false
    }
    private let budget: NativeCodexMultiplexedRPCBudget
    private var entries: [ObjectIdentifier: Entry] = [:]
    // Wire identity is exact UTF-8, not Swift String canonical equivalence.
    private var threads: [Data: ObjectIdentifier] = [:]
    private var retiredThreads: Set<Data> = []
    private var bootstrap: ObjectIdentifier?
    private var exhausted = false
    private(set) var failure: NativeCodexTransportError?
    // Matches the writer's independent retained-owner lifetime limit. Records
    // remain for this connection; retirement never makes a wire ID reusable.
    static let maximumLifetimeRuns = 32
    private var lifetimeRuns = 0
    private var retainedRuns: [Run] = []

    private let physicalIdentity: NativeCodexMultiplexedProcessIO.Identity?
    private let physicalLease: NativeCodexStateLease?

    init(budget: NativeCodexMultiplexedRPCBudget,
         physicalIdentity: NativeCodexMultiplexedProcessIO.Identity? = nil,
         physicalLease: NativeCodexStateLease? = nil) {
        self.budget = budget; self.physicalIdentity = physicalIdentity
        self.physicalLease = physicalLease
    }

    func register(_ run: Run) throws {
        try checkOpen()
        let key = ObjectIdentifier(run)
        guard entries[key] == nil, !retainedRuns.contains(where: { $0 === run }),
              budget.isRunOpen(run) else {
            throw NativeCodexTransportError.invalidRequest
        }
        guard entries.count < 4 else { throw NativeCodexTransportError.busy }
        guard lifetimeRuns < Self.maximumLifetimeRuns, !exhausted else {
            throw NativeCodexTransportError.sessionExhausted
        }
        entries[key] = Entry(run: run); retainedRuns.append(run); lifetimeRuns += 1
    }

    /// Serialize allocation only. Already bound siblings remain routable.
    func beginThread(_ run: Run) throws {
        try checkOpen()
        let key = ObjectIdentifier(run)
        let entry = try owned(run)
        guard !entry.sealed, budget.isRunOpen(run), entry.thread == nil, !entry.threadConfirmed else {
            throw NativeCodexTransportError.invalidRequest
        }
        guard bootstrap == nil else { throw NativeCodexTransportError.busy }
        bootstrap = key
    }

    /// The only unknown-thread event admitted here is thread/started, allocated
    /// to the sole outstanding handshake. Known threads retain their own owner.
    func observedThread(_ thread: String) throws -> Route {
        try wire {
            try valid(thread)
            if let key = threads[Data(thread.utf8)], let entry = entries[key] { return route(entry) }
            guard !retiredThreads.contains(Data(thread.utf8)), let key = bootstrap,
                  var entry = entries[key], entry.thread == nil else { throw NativeCodexTransportError.unexpectedResponse }
            entry.thread = thread; entries[key] = entry; threads[Data(thread.utf8)] = key
            return route(entry)
        }
    }

    func confirmThread(_ thread: String, for run: Run) throws -> Route {
        try wire {
            try valid(thread)
            let key = ObjectIdentifier(run)
            var entry = try owned(run)
            guard bootstrap == key, !entry.threadConfirmed,
                  entry.thread == nil || same(entry.thread, thread),
                  threads[Data(thread.utf8)] == nil || threads[Data(thread.utf8)] == key,
                  !retiredThreads.contains(Data(thread.utf8)) else { throw NativeCodexTransportError.unexpectedResponse }
            entry.thread = thread; entry.threadConfirmed = true
            entries[key] = entry; threads[Data(thread.utf8)] = key; bootstrap = nil
            return route(entry)
        }
    }

    func beginTurn(_ run: Run) throws {
        try checkOpen()
        var entry = try owned(run)
        guard !entry.sealed, budget.isRunOpen(run), entry.threadConfirmed, !entry.turnRequested else {
            throw NativeCodexTransportError.invalidRequest
        }
        entry.turnRequested = true; entries[ObjectIdentifier(run)] = entry
    }

    func observedTurn(_ turn: String, thread: String) throws -> Route {
        try wire {
            try valid(thread); try valid(turn)
            guard let key = threads[Data(thread.utf8)], var entry = entries[key],
                  entry.threadConfirmed, entry.turnRequested,
                  entry.turn == nil || same(entry.turn, turn) else { throw NativeCodexTransportError.unexpectedResponse }
            entry.turn = turn; entries[key] = entry
            return route(entry)
        }
    }

    func confirmTurn(_ turn: String, for run: Run) throws -> Route {
        try wire {
            try valid(turn)
            var entry = try owned(run)
            guard entry.threadConfirmed, entry.turnRequested, !entry.turnConfirmed,
                  entry.turn == nil || same(entry.turn, turn) else { throw NativeCodexTransportError.unexpectedResponse }
            entry.turn = turn; entry.turnConfirmed = true; entries[ObjectIdentifier(run)] = entry
            return route(entry)
        }
    }

    /// Exact known identity only. Early events may be retained by the enclosing
    /// bounded queue but must not dispatch while confirmed is false or sealed true.
    func lookup(thread: String, turn: String) throws -> Route {
        try wire {
            try valid(thread); try valid(turn)
            guard let key = threads[Data(thread.utf8)], let entry = entries[key], same(entry.turn, turn) else {
                throw NativeCodexTransportError.unexpectedResponse
            }
            return route(entry)
        }
    }

    @discardableResult func seal(_ run: Run) -> Bool {
        let key = ObjectIdentifier(run)
        guard var entry = entries[key], entry.run === run else { return false }
        entry.sealed = true; entries[key] = entry; budget.seal(run)
        return true
    }

    /// Call only from the outside retirement observer after complete native and
    /// transport settlement. This erases routes, but does not release RPC capacity.
    /// An unresolved bootstrap can retire only when no thread/start write was
    /// claimed and its RPC writer/response accounting settled. The caller must
    /// also join the startup controller. Otherwise retain it through identity
    /// resolution or discard the whole owner after physical account settlement.
    func retire(_ run: Run) throws {
        try retire(run, unwrittenThreadStartSettled: budget.unwrittenThreadStartSettled(run))
    }

    /// Retire against a preflight authority taken while the RPC reservation still
    /// existed. A retirement transaction that releases the reservation first can
    /// no longer ask the budget about it, so the observation travels in the token.
    func retire(_ run: Run, authority: NativeCodexMultiplexedRPCBudget.Retirement) throws {
        guard authority.identifies(run) else { throw NativeCodexTransportError.invalidRequest }
        try retire(run, unwrittenThreadStartSettled: authority.unwrittenThreadStartSettled)
    }

    /// The exact child's joined I/O can settle a claimed bootstrap without an
    /// invented ACK. This route never reopens the sealed physical connection.
    func retireAfterProcessLoss(_ run: Run,
        authority: NativeCodexMultiplexedRPCBudget.Retirement,
        process: NativeCodexMultiplexedProcessIO.JoinedProcessIO) throws {
        guard failure != nil, authority.identifies(run),
              process.identifies(physicalIdentity, lease: physicalLease) else {
            throw NativeCodexTransportError.invalidRequest
        }
        try retire(run, unwrittenThreadStartSettled: false, processLost: true)
    }

    private func retire(_ run: Run, unwrittenThreadStartSettled: Bool,
                        processLost: Bool = false) throws {
        let entry = try owned(run), key = ObjectIdentifier(run)
        guard entry.sealed else { throw NativeCodexTransportError.invalidRequest }
        if bootstrap == key {
            guard processLost || (entry.thread == nil && unwrittenThreadStartSettled) else {
                throw NativeCodexTransportError.invalidRequest
            }
            bootstrap = nil
        }
        if let thread = entry.thread { threads.removeValue(forKey: Data(thread.utf8)); retiredThreads.insert(Data(thread.utf8)) }
        entries.removeValue(forKey: key)
        if lifetimeRuns == Self.maximumLifetimeRuns { exhausted = true }
    }

    func isRetired(thread: String) -> Bool { retiredThreads.contains(Data(thread.utf8)) }
    func sealAccount(_ cause: NativeCodexTransportError) {
        guard failure == nil else { return }
        failure = cause; budget.sealAccount()
        for key in Array(entries.keys) { entries[key]?.sealed = true }
    }

    private func owned(_ run: Run) throws -> Entry {
        guard let entry = entries[ObjectIdentifier(run)], entry.run === run else {
            throw NativeCodexTransportError.invalidRequest
        }
        return entry
    }
    private func route(_ entry: Entry) -> Route {
        Route(run: entry.run, threadID: entry.thread!, turnID: entry.turn,
              confirmed: entry.threadConfirmed && entry.turnConfirmed,
              sealed: entry.sealed || !budget.isRunOpen(entry.run))
    }
    private func checkOpen() throws { if let failure { throw failure } }
    private func same(_ lhs: String?, _ rhs: String) -> Bool {
        lhs.map { Data($0.utf8) == Data(rhs.utf8) } ?? false
    }
    private func valid(_ id: String) throws {
        guard !id.isEmpty, id.utf8.count <= 256,
              !id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw NativeCodexTransportError.malformedFrame
        }
    }
    private func wire<T>(_ operation: () throws -> T) throws -> T {
        try checkOpen()
        do { return try operation() }
        catch {
            let cause = error as? NativeCodexTransportError ?? .malformedFrame
            sealAccount(cause); throw cause
        }
    }
}
