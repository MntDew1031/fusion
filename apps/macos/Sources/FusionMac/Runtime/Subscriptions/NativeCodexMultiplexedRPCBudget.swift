import Foundation

/// Accounting for one physical multiplexed connection, not grant or cleanup authority.
/// The future transport owns these tokens and applies observations only after its
/// exact writer/continuation joins. Native settlement remains the run owner's job.
final class NativeCodexMultiplexedRPCBudget: @unchecked Sendable {
    enum Phase: CaseIterable, Sendable {
        case threadStart, turnStart, interrupt, unsubscribe
        var isCleanup: Bool { self == .interrupt || self == .unsubscribe }
    }
    final class Run: Sendable { fileprivate init() {} }
    final class Ticket: Sendable {
        let id: Int
        fileprivate let run: Run?
        fileprivate let phase: Phase?
        fileprivate init(id: Int, run: Run?, phase: Phase?) {
            self.id = id; self.run = run; self.phase = phase
        }
    }
    /// Opaque preflight authority for one retirement transaction. It carries the
    /// thread-start observation taken while the reservation still existed, so a
    /// later step cannot depend on a reservation this same transaction removes.
    /// Holding one grants nothing: the commit revalidates before releasing.
    final class Retirement: Sendable {
        fileprivate let run: Run
        fileprivate let identity: UUID
        fileprivate let threadStartUnwritten: Bool
        fileprivate init(run: Run, identity: UUID, threadStartUnwritten: Bool) {
            self.run = run; self.identity = identity
            self.threadStartUnwritten = threadStartUnwritten
        }
        func identifies(_ candidate: Run) -> Bool { run === candidate }
        var unwrittenThreadStartSettled: Bool { threadStartUnwritten }
    }

    struct Snapshot: Equatable, Sendable {
        let admittedRuns: Int
        let ordinaryRPCs: Int
        let cleanupRPCs: Int
        let lastIssuedID: Int
        let unreservedIDs: Int
        let sealed: Bool
        /// Accounting alone never proves physical account/process settlement.
        var isAccountingIdle: Bool { admittedRuns == 0 && ordinaryRPCs == 0 && cleanupRPCs == 0 }
    }
    private struct Reservation {
        let token: Run
        var issued: Set<Phase> = []
        var sealed = false
        var turnStartWriteClaimed = false
        var threadStartWriteClaimed = false
        /// Identity of the retirement transaction that owns this reservation.
        /// While set, no further RPC may be issued and no other path may remove
        /// the reservation, so a commit cannot be invalidated from outside.
        var retirement: UUID?
        var unspentCredits: Int { Phase.allCases.count - issued.count }
    }
    private struct Pending {
        let token: Ticket
        var writeClaimed = false
        var writerJoined = false
        var responseResolved = false
    }
    private let lock = NSLock()
    private var runs: [ObjectIdentifier: Reservation] = [:]
    private var pending: [ObjectIdentifier: Pending] = [:]
    private var lastID = 0
    private var sealed = false
    private static let maximumRuns = 4
    private static let slotsPerKind = 4

    var snapshot: Snapshot {
        lock.withLock {
            Snapshot(admittedRuns: runs.count, ordinaryRPCs: count(cleanup: false),
                cleanupRPCs: count(cleanup: true), lastIssuedID: lastID,
                unreservedIDs: availableIDs, sealed: sealed)
        }
    }
    func reserveRun() throws -> Run {
        try lock.withLock {
            guard !sealed else { throw NativeCodexTransportError.cancelled }
            guard runs.count < Self.maximumRuns else { throw NativeCodexTransportError.busy }
            guard availableIDs >= Phase.allCases.count else { throw NativeCodexTransportError.sessionExhausted }
            let token = Run()
            runs[ObjectIdentifier(token)] = Reservation(token: token)
            return token
        }
    }
    func beginAccountRequest() throws -> Ticket {
        try lock.withLock {
            guard !sealed else { throw NativeCodexTransportError.cancelled }
            guard count(cleanup: false) < Self.slotsPerKind else { throw NativeCodexTransportError.busy }
            guard availableIDs > 0 else { throw NativeCodexTransportError.sessionExhausted }
            return issue(run: nil, phase: nil)
        }
    }
    func begin(_ phase: Phase, for run: Run) throws -> Ticket {
        try lock.withLock {
            let key = ObjectIdentifier(run)
            guard !sealed, var reservation = runs[key], reservation.token === run else {
                throw NativeCodexTransportError.cancelled
            }
            guard reservation.retirement == nil else { throw NativeCodexTransportError.cancelled }
            guard !reservation.sealed || phase.isCleanup else { throw NativeCodexTransportError.cancelled }
            guard !reservation.issued.contains(phase) else { throw NativeCodexTransportError.invalidRequest }
            guard count(cleanup: phase.isCleanup) < Self.slotsPerKind else { throw NativeCodexTransportError.busy }
            if phase.isCleanup {
                guard !pending.values.contains(where: { $0.token.run === run && $0.token.phase?.isCleanup == true }) else {
                    throw NativeCodexTransportError.busy
                }
            }
            // Every unissued phase already owns its ID credit; unrelated work
            // cannot consume it. Claiming the credit and ID is one locked step.
            guard lastID < NativeCodexProtocol.maximumRequests else { throw NativeCodexTransportError.sessionExhausted }
            reservation.issued.insert(phase); runs[key] = reservation
            return issue(run: run, phase: phase)
        }
    }
    @discardableResult func seal(_ run: Run) -> Bool {
        lock.withLock {
            let key = ObjectIdentifier(run)
            guard var value = runs[key], value.token === run else { return false }
            value.sealed = true; runs[key] = value; return true
        }
    }
    func sealAccount() { lock.withLock { sealed = true } }

    /// Called immediately before attempting physical I/O. Once claimed, even a
    /// write that fails may have sent bytes and cannot prove "turn never started".
    func claimWrite(_ ticket: Ticket) -> Bool {
        lock.withLock {
            let key = ObjectIdentifier(ticket)
            guard !sealed, var value = pending[key], value.token === ticket,
                  !value.writeClaimed, !value.writerJoined, !value.responseResolved else { return false }
            if let run = ticket.run {
                guard var reservation = runs[ObjectIdentifier(run)], reservation.token === run,
                      !reservation.sealed || ticket.phase?.isCleanup == true else { return false }
                if ticket.phase == .turnStart {
                    reservation.turnStartWriteClaimed = true
                }
                if ticket.phase == .threadStart { reservation.threadStartWriteClaimed = true }
                runs[ObjectIdentifier(run)] = reservation
            }
            value.writeClaimed = true; pending[key] = value; return true
        }
    }
    /// A response route must be installed before any writer can claim this ID.
    func canRegisterResponse(_ ticket: Ticket) -> Bool {
        lock.withLock {
            guard !sealed, let value = pending[ObjectIdentifier(ticket)], value.token === ticket else { return false }
            return !value.writeClaimed && !value.writerJoined && !value.responseResolved
        }
    }
    /// Reader provenance includes actual write admission, not merely issuance of
    /// a numeric request ID. A response to an unclaimed request is unsolicited.
    func writeWasClaimed(_ ticket: Ticket) -> Bool? {
        lock.withLock {
            guard let value = pending[ObjectIdentifier(ticket)], value.token === ticket else { return nil }
            return value.writeClaimed
        }
    }
    @discardableResult func writerJoined(_ ticket: Ticket) -> Bool {
        observe(ticket, writer: true)
    }
    /// Includes a cancelled continuation. The router independently validates
    /// reply provenance; an untrusted wire ID must never call this directly.
    @discardableResult func responseResolved(_ ticket: Ticket) -> Bool {
        observe(ticket, writer: false)
    }
    func turnStartWriteWasClaimed(_ run: Run) -> Bool? {
        lock.withLock { runs[ObjectIdentifier(run)]?.turnStartWriteClaimed }
    }
    func isRunOpen(_ run: Run) -> Bool {
        lock.withLock {
            guard !sealed, let value = runs[ObjectIdentifier(run)], value.token === run else { return false }
            return !value.sealed
        }
    }
    /// Accounting observation only. The enclosing observer must also join its
    /// startup controller before retiring an unstarted routing handshake.
    func unwrittenThreadStartSettled(_ run: Run) -> Bool {
        lock.withLock {
            guard let value = runs[ObjectIdentifier(run)], value.token === run,
                  value.sealed, !value.threadStartWriteClaimed else { return false }
            return !pending.values.contains { $0.token.run === run && $0.token.phase == .threadStart }
        }
    }
    /// Preflight one retirement without releasing anything. Returns nil under the
    /// same conditions that would refuse `retireReservation`, so a caller can
    /// validate every prerequisite before taking an irreversible step.
    /// Preflight one retirement and freeze the reservation in the same locked
    /// step. Freezing is what makes the later commit unconditional: no concurrent
    /// `begin` — ordinary or cleanup — and no competing removal can invalidate an
    /// authority that is already held. A second preflight is refused.
    func prepareRetirement(_ run: Run) -> Retirement? {
        lock.withLock {
            let key = ObjectIdentifier(run)
            guard var value = runs[key], value.token === run, value.sealed,
                  value.retirement == nil,
                  !pending.values.contains(where: { $0.token.run === run }) else { return nil }
            let identity = UUID()
            let unwritten = !value.threadStartWriteClaimed && !pending.values.contains {
                $0.token.run === run && $0.token.phase == .threadStart
            }
            value.retirement = identity; runs[key] = value
            return Retirement(run: run, identity: identity, threadStartUnwritten: unwritten)
        }
    }

    /// Release the reservation this exact frozen transaction owns. A stale or
    /// foreign token matches nothing, so it can neither release a successor nor
    /// release the same reservation twice.
    @discardableResult func commitRetirement(_ authority: Retirement) -> Bool {
        lock.withLock {
            let key = ObjectIdentifier(authority.run)
            guard let value = runs[key], value.token === authority.run,
                  value.retirement == authority.identity else { return false }
            runs.removeValue(forKey: key); return true
        }
    }

    /// Release the freeze without releasing the reservation, for a transaction
    /// whose routing retirement refused. The reservation keeps its sealed state,
    /// so aborting restores exactly the cleanup-only issuance it had before and
    /// never reopens ordinary issuance. A stale or foreign token changes nothing.
    @discardableResult func abortRetirement(_ authority: Retirement) -> Bool {
        lock.withLock {
            let key = ObjectIdentifier(authority.run)
            guard var value = runs[key], value.token === authority.run,
                  value.retirement == authority.identity else { return false }
            value.retirement = nil; runs[key] = value; return true
        }
    }

    /// Only the outside run retirement observer may return this reservation,
    /// after native settlement. This check adds RPC ownership, not native proof.
    @discardableResult func retireReservation(_ run: Run) -> Bool {
        lock.withLock {
            let key = ObjectIdentifier(run)
            guard let value = runs[key], value.token === run, value.sealed,
                  value.retirement == nil,
                  !pending.values.contains(where: { $0.token.run === run }) else { return false }
            runs.removeValue(forKey: key); return true
        }
    }
    private func observe(_ ticket: Ticket, writer: Bool) -> Bool {
        lock.withLock {
            let key = ObjectIdentifier(ticket)
            guard var value = pending[key], value.token === ticket else { return false }
            if writer {
                guard !value.writerJoined else { return false }
                value.writerJoined = true
            } else {
                guard !value.responseResolved else { return false }
                value.responseResolved = true
            }
            if value.writerJoined && value.responseResolved { pending.removeValue(forKey: key) }
            else { pending[key] = value }
            return true
        }
    }
    private var availableIDs: Int {
        NativeCodexProtocol.maximumRequests - lastID - runs.values.reduce(0) { $0 + $1.unspentCredits }
    }
    private func count(cleanup: Bool) -> Int {
        pending.values.filter { ($0.token.phase?.isCleanup ?? false) == cleanup }.count
    }
    private func issue(run: Run?, phase: Phase?) -> Ticket {
        lastID += 1
        let ticket = Ticket(id: lastID, run: run, phase: phase)
        pending[ObjectIdentifier(ticket)] = Pending(token: ticket)
        return ticket
    }
}
