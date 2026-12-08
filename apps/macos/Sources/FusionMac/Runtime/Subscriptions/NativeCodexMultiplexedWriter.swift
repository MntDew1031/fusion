import Foundation

/// One connection's bounded, serialized physical writer. The transport owns the
/// child, RPC provenance, and native grants; this queue never releases that lease.
/// Every accepted job must be joined, even when its consumer is cancelled.
final class NativeCodexMultiplexedWriter: @unchecked Sendable {
    typealias Run = NativeCodexMultiplexedRPCBudget.Run
    enum Lane: Sendable {
        case ordinary(Run?), cleanup(Run), nativeReply(Run)
        fileprivate var owner: Run? {
            switch self { case .ordinary(let run): run; case .cleanup(let run), .nativeReply(let run): run }
        }
        fileprivate var kind: Int {
            switch self { case .ordinary: 0; case .cleanup: 1; case .nativeReply: 2 }
        }
    }
    enum Outcome: Equatable, Sendable {
        case written, cancelledBeforeWrite, writeFailed
    }
    final class Job: Sendable {
        fileprivate let identity: UUID
        fileprivate let lane: Lane
        fileprivate let bytes: Int
        fileprivate let root: Task<Outcome, Never>
        fileprivate init(identity: UUID, lane: Lane, bytes: Int, root: Task<Outcome, Never>) {
            self.identity = identity; self.lane = lane; self.bytes = bytes; self.root = root
        }
    }
    struct Snapshot: Equatable, Sendable {
        let jobs: Int
        let retainedBytes: Int
        let sealed: Bool
    }
    /// Queue-local join evidence, deliberately distinct from vendor-process or
    /// native-command settlement. It cannot be transferred to another writer.
    final class JoinedWrites: Sendable {
        let encounteredWriteFailure: Bool
        private let writerIdentity: UUID
        fileprivate init(writerIdentity: UUID, failed: Bool) {
            self.writerIdentity = writerIdentity; encounteredWriteFailure = failed
        }
        func belongs(to writer: NativeCodexMultiplexedWriter) -> Bool { writerIdentity == writer.identity }
    }
    private let identity = UUID()
    private struct Owner {
        let token: Run
        var sealed = false
    }
    private let lock = NSLock()
    private let physicalWrite: @Sendable (Data) throws -> Void
    private let didReturnBody: @Sendable () async -> Void
    private var pending: [UUID: Job] = [:]
    private var owners: [ObjectIdentifier: Owner] = [:]
    private var tail: Task<Outcome, Never>?
    private var sealed = false
    private var failed = false
    private static let perLane = 4
    // Independent conservative cap, not derived from consumed RPC IDs: early
    // retirement returns unused ID credits. Admission/idle rotation must check
    // this owner budget too. Tombstones never leave a live writer instance.
    private static let maximumOwners = NativeCodexProtocol.maximumRequests / 4
    static let maximumQueuedBytes = 12 * NativeCodexProtocol.maximumFrameBytes

    init(write: @escaping @Sendable (Data) throws -> Void,
         didReturnBody: @escaping @Sendable () async -> Void = {}) {
        physicalWrite = write; self.didReturnBody = didReturnBody
    }
    var snapshot: Snapshot {
        lock.withLock { .init(jobs: pending.count, retainedBytes: pending.values.reduce(0) { $0 + $1.bytes }, sealed: sealed) }
    }

    /// `authorize` must be a synchronous, non-I/O admission check against the
    /// original RPC ticket or native publication fence. It runs immediately before
    /// the physical write, without an intervening await or this queue's mutex.
    /// A refusal must throw before side effects; a physical write failure instead
    /// seals the entire connection because some bytes may already have escaped.
    func enqueue(_ frame: Data, lane: Lane,
                 authorize: @escaping @Sendable () throws -> Void) throws -> Job {
        guard !frame.isEmpty, frame.count <= NativeCodexProtocol.maximumFrameBytes,
              frame.last == 10, !frame.dropLast().contains(10) else {
            throw NativeCodexTransportError.invalidRequest
        }
        return try lock.withLock {
            guard !sealed else { throw NativeCodexTransportError.cancelled }
            guard pending.values.filter({ $0.lane.kind == lane.kind }).count < Self.perLane,
                  pending.values.reduce(0, { $0 + $1.bytes }) <= Self.maximumQueuedBytes - frame.count else {
                throw NativeCodexTransportError.busy
            }
            if let run = lane.owner {
                let key = ObjectIdentifier(run)
                if let owner = owners[key] {
                    guard !owner.sealed || lane.kind == 1 else { throw NativeCodexTransportError.cancelled }
                } else {
                    guard owners.count < Self.maximumOwners else { throw NativeCodexTransportError.sessionExhausted }
                }
                if lane.kind != 0 {
                    guard !pending.values.contains(where: { $0.lane.kind == lane.kind && $0.lane.owner === run }) else {
                        throw NativeCodexTransportError.busy
                    }
                }
                if owners[key] == nil { owners[key] = Owner(token: run) }
            }
            let identity = UUID(), predecessor = tail
            // The accepted roots form a bounded FIFO. Each root joins its exact
            // predecessor, including its return hook, before any physical I/O.
            let root = Task.detached { [self] in
                if let predecessor { _ = await predecessor.value }
                let outcome: Outcome
                let admitted = lock.withLock {
                    !sealed && (lane.owner.map { owners[ObjectIdentifier($0)]?.sealed != true || lane.kind == 1 } ?? true)
                }
                if !admitted { outcome = .cancelledBeforeWrite }
                else {
                    do { try authorize() }
                    catch {
                        await didReturnBody()
                        return Outcome.cancelledBeforeWrite
                    }
                    do { try physicalWrite(frame); outcome = .written }
                    catch {
                        lock.withLock { failed = true; sealed = true }
                        outcome = .writeFailed
                    }
                }
                await didReturnBody()
                return outcome
            }
            let job = Job(identity: identity, lane: lane, bytes: frame.count, root: root)
            pending[identity] = job; tail = root
            return job
        }
    }

    /// Seal before awaiting any controller. The caller must also synchronously
    /// seal its RPC/native admission; a write already claimed there remains owned.
    func seal(_ run: Run) {
        lock.withLock {
            let key = ObjectIdentifier(run)
            if var owner = owners[key] { owner.sealed = true; owners[key] = owner }
            else if owners.count < Self.maximumOwners { owners[key] = Owner(token: run, sealed: true) }
            // If full, this unseen owner has no queued work and can never gain
            // admission on this instance. Do not interrupt an existing sibling.
        }
    }
    func sealAccount() { lock.withLock { sealed = true } }

    /// Outside observation of the original Task.value is the join proof. Consumer
    /// cancellation does not free a pending slot or erase partially written I/O.
    func join(_ job: Job) async throws -> Outcome {
        let original = lock.withLock { pending[job.identity] === job }
        guard original else { throw NativeCodexTransportError.invalidRequest }
        let result = await job.root.value
        lock.withLock {
            if pending[job.identity] === job { pending.removeValue(forKey: job.identity) }
        }
        return result
    }

    /// Physical process shutdown must be initiated independently if I/O is held;
    /// this method does not kill a child or claim any native-command settlement.
    /// It joins only this writer's accepted roots after closing future admission.
    func sealAndJoin() async -> JoinedWrites {
        let jobs = lock.withLock { sealed = true; return Array(pending.values) }
        for job in jobs {
            _ = await job.root.value
            lock.withLock {
                if pending[job.identity] === job { pending.removeValue(forKey: job.identity) }
            }
        }
        return lock.withLock { JoinedWrites(writerIdentity: identity, failed: failed) }
    }
}
