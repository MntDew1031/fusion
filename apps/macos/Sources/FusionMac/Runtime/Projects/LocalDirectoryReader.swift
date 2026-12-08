import Foundation
import FusionCore

/// One process-wide reader. A URL, model or caller-created cursor is never an
/// authority: only a scoped child lease starts a listing, and continuations must
/// match this actor's live registry. All blocking filesystem work runs off-actor.
actor LocalDirectoryReader: ProjectDirectoryReading {
    private final class Job: @unchecked Sendable {
        let id: UUID
        let listing: ReaderListing
        let cancellation: ReaderCancellation
        let continuation: CheckedContinuation<DirectoryPage, Error>
        let consumedCursor: UUID?
        var active: ProjectResourceBudget.Reservation?
        var queued: ProjectResourceBudget.Reservation?
        var finishing = false

        init(id: UUID, listing: ReaderListing, cancellation: ReaderCancellation,
             continuation: CheckedContinuation<DirectoryPage, Error>, consumedCursor: UUID?) {
            self.id = id; self.listing = listing; self.cancellation = cancellation
            self.continuation = continuation; self.consumedCursor = consumedCursor
        }
    }

    private struct IdleCursor {
        let cursor: DirectoryCursor
        let listing: ReaderListing
        let age: UInt64
    }

    private struct Disposal {
        let id = UUID()
        let listing: ReaderListing
    }
    private struct ScopeWaiter {
        let jobs: Set<UUID>
        let disposals: Set<UUID>
        let continuation: CheckedContinuation<Void, Never>
    }

    private let budget: ProjectResourceBudget
    private let traversal: ReaderTraversal
    private let blockingExecutor = ReaderBlockingExecutor()
    private var jobs: [UUID: Job] = [:]
    private var queue: [UUID] = []
    private var cursors: [UUID: IdleCursor] = [:]
    private var age: UInt64 = 0
    private var stopped = false
    private var disposals: [UUID: ProjectCursorBinding] = [:]
    private var scopeWaiters: [ScopeWaiter] = []
    private var shutdownWaiters: [CheckedContinuation<Void, Never>] = []

    init(budget: ProjectResourceBudget,
         fileSystem: any ReaderFileSystem = ReaderPOSIXFileSystem(),
         clock: any ReaderClock = ReaderSystemClock()) {
        self.budget = budget
        traversal = ReaderTraversal(fileSystem: fileSystem, budget: budget, clock: clock)
    }

    /// Consumes the distinct child lease on ALL paths, including invalid input,
    /// cancellation before admission, and a full queue. A partial page transfers
    /// its lifetime to the returned cursor; a complete page closes it.
    func start(root: any ProjectReaderRootLease, binding: ProjectCursorBinding) async throws -> DirectoryPage {
        guard !stopped, !Task.isCancelled else {
            let retired = retire([ReaderListing(root: root, binding: binding)])
            await disposeAll(retired)
            throw ProjectError.cancelled
        }
        guard root.profileID == binding.profileID, root.grantID == binding.grantID,
              root.grantRevision == binding.grantRevision, root.windowID == binding.windowID else {
            let retired = retire([ReaderListing(root: root, binding: binding)])
            await disposeAll(retired)
            throw ProjectError.wrongOwner
        }
        return try await submit(ReaderListing(root: root, binding: binding), consumedCursor: nil)
    }

    func next(_ cursor: DirectoryCursor, expecting binding: ProjectCursorBinding) async throws -> DirectoryPage {
        guard !stopped else { throw ProjectError.cancelled }
        guard cursor.binding == binding, let idle = cursors[cursor.id], idle.cursor == cursor else {
            throw ProjectError.invalidCursor
        }
        // Consume before any await: concurrent calls and replay cannot advance
        // the same stream. Each partial page mints a new single-use cursor ID.
        cursors.removeValue(forKey: cursor.id)
        return try await submit(idle.listing, consumedCursor: cursor.id)
    }

    func close(_ cursor: DirectoryCursor) async {
        if let idle = cursors[cursor.id], idle.cursor == cursor {
            cursors.removeValue(forKey: cursor.id)
            let retired = retire([idle.listing])
            await disposeAll(retired)
        } else if let job = jobs.values.first(where: {
            $0.consumedCursor == cursor.id && $0.listing.binding == cursor.binding
        }) {
            await cancelJob(job.id)
        }
    }

    func cancel(windowID: UUID, paneID: UUID) async {
        let matchingJobs = jobs.values.filter {
            $0.listing.binding.windowID == windowID && $0.listing.binding.paneID == paneID
        }
        let matchingCursors = cursors.values.filter {
            $0.cursor.binding.windowID == windowID && $0.cursor.binding.paneID == paneID
        }
        // Snapshot both registries and invalidate every captured worker before
        // suspending. A newer generation admitted during old lease disposal is
        // not part of this cancellation and must retain its own cursor.
        for job in matchingJobs { job.cancellation.cancel() }
        for idle in matchingCursors {
            cursors.removeValue(forKey: idle.cursor.id)
        }
        let retired = retire(matchingCursors.map(\.listing))
        for job in matchingJobs { await cancelJob(job.id) }
        await disposeAll(retired)
    }

    /// A snapshot barrier, unlike lightweight cancel(). Retired cursor batches
    /// remain discoverable here even after an earlier caller removed them from
    /// the cursor registry and suspended in their root-lease disposal.
    func quiesce(windowID: UUID, paneID: UUID) async {
        func matches(_ binding: ProjectCursorBinding) -> Bool {
            binding.windowID == windowID && binding.paneID == paneID
        }
        let matchingJobs = jobs.values.filter { matches($0.listing.binding) }
        let matchingCursors = cursors.values.filter { matches($0.cursor.binding) }
        for job in matchingJobs { job.cancellation.cancel() }
        for idle in matchingCursors { cursors.removeValue(forKey: idle.cursor.id) }
        let retired = retire(matchingCursors.map(\.listing))
        let jobIDs = Set(matchingJobs.map(\.id))
        let disposalIDs = Set(disposals.filter { matches($0.value) }.map(\.key))
        for job in matchingJobs { await cancelJob(job.id) }
        await disposeAll(retired)
        if isFinished(jobs: jobIDs, disposals: disposalIDs) { return }
        await withCheckedContinuation {
            scopeWaiters.append(ScopeWaiter(jobs: jobIDs, disposals: disposalIDs, continuation: $0))
        }
    }

    /// Waits for actual admitted kernel work and lease disposal, not merely a
    /// cancellation signal. No new requests are admitted after this call.
    func shutdown() async {
        stopped = true
        let existing = Array(cursors.values)
        cursors.removeAll()
        // Count the entire retired batch before the first suspension. A second
        // shutdown must not return while this call still owns undisposed roots.
        let retired = retire(existing.map(\.listing))
        for job in jobs.values { job.cancellation.cancel() }
        for id in Array(queue) { await cancelJob(id) }
        await disposeAll(retired)
        if jobs.isEmpty, disposals.isEmpty { return }
        await withCheckedContinuation { shutdownWaiters.append($0) }
    }

    private func submit(_ listing: ReaderListing, consumedCursor: UUID?) async throws -> DirectoryPage {
        let id = UUID()
        let cancellation = ReaderCancellation()
        if Task.isCancelled { cancellation.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let job = Job(id: id, listing: listing, cancellation: cancellation,
                              continuation: continuation, consumedCursor: consumedCursor)
                jobs[id] = job
                do {
                    try cancellation.check()
                    guard !stopped else { throw ProjectError.cancelled }
                    if queue.isEmpty, let reservation = tryActive(job) {
                        launch(job, reservation: reservation)
                    } else {
                        do {
                            job.queued = try budget.reserve([.init(.queuedEnumeration)], windowID: listing.binding.windowID)
                        } catch { throw Self.budgetError(error) }
                        queue.append(id)
                        drain()
                    }
                } catch {
                    Task { await finish(job, result: .failure(error)) }
                }
            }
        } onCancel: {
            // This flag does not release a descriptor, lease or reservation.
            cancellation.cancel()
            Task { await self.cancelJob(id) }
        }
    }

    private func tryActive(_ job: Job) -> ProjectResourceBudget.Reservation? {
        try? budget.reserve([.init(.activeEnumeration)], windowID: job.listing.binding.windowID)
    }

    private func launch(_ job: Job, reservation: ProjectResourceBudget.Reservation) {
        job.queued?.release(); job.queued = nil
        job.active = reservation
        let traversal = self.traversal
        let blockingExecutor = self.blockingExecutor
        Task.detached {
            let result: Result<ReaderBatch, Error>
            do {
                try job.cancellation.check()
                try await self.admitCursor(job)
                try await job.listing.root.validate()
                try job.cancellation.check()
                let batch = try await blockingExecutor.read(traversal, listing: job.listing,
                                                           cancellation: job.cancellation)
                try await job.listing.root.validate()
                try job.cancellation.check()
                result = .success(batch)
            } catch { result = .failure(error) }
            await self.finish(job, result: result)
        }
    }

    private func admitCursor(_ job: Job) async throws {
        guard jobs[job.id] === job, !job.finishing else { throw ProjectError.cancelled }
        try job.cancellation.check()
        // Every live stream is charged, even if its first page reaches EOF.
        // Evict an inactive cursor before opening, never after speculative I/O.
        try await reserveCursor(for: job.listing, cancellation: job.cancellation)
        try job.cancellation.check()
    }

    private func drain() {
        guard !stopped else { return }
        // FIFO among requests whose window has capacity; a saturated window
        // does not block another window from using the other global slots.
        var index = 0
        while index < queue.count {
            let id = queue[index]
            guard let job = jobs[id] else { queue.remove(at: index); continue }
            guard let reservation = tryActive(job) else { index += 1; continue }
            queue.remove(at: index)
            launch(job, reservation: reservation)
        }
    }

    private func cancelJob(_ id: UUID) async {
        guard let job = jobs[id] else { return }
        job.cancellation.cancel()
        if job.queued != nil, !job.finishing {
            queue.removeAll { $0 == id }
            await finish(job, result: .failure(ProjectError.cancelled))
        }
        // Active jobs remain reserved until their worker calls finish.
    }

    private func finish(_ job: Job, result: Result<ReaderBatch, Error>) async {
        guard jobs[job.id] === job, !job.finishing else { return }
        job.finishing = true
        var output: Result<DirectoryPage, Error>
        do {
            let batch = try result.get()
            try job.cancellation.check()
            let cursor: DirectoryCursor?
            if batch.complete { cursor = nil }
            else {
                guard job.listing.cursorReservation != nil else { throw ProjectError.invalidCursor }
                try await job.listing.root.validate()
                try job.cancellation.check()
                cursor = DirectoryCursor(binding: job.listing.binding)
            }
            let page = try DirectoryPage(binding: job.listing.binding, entries: batch.entries,
                                         nextCursor: cursor, completeness: batch.complete ? .complete : .partial)
            if let cursor {
                age &+= 1
                cursors[cursor.id] = IdleCursor(cursor: cursor, listing: job.listing, age: age)
            } else {
                await dispose(job.listing)
                try job.cancellation.check()
            }
            output = .success(page)
        } catch {
            await dispose(job.listing)
            output = .failure((error as? ProjectError) ?? Self.budgetError(error))
        }
        job.queued?.release(); job.queued = nil
        job.active?.release(); job.active = nil
        jobs.removeValue(forKey: job.id)
        queue.removeAll { $0 == job.id }
        drain()
        job.continuation.resume(with: output)
        resumeShutdownIfFinished()
    }

    private func resumeShutdownIfFinished() {
        let ready = scopeWaiters.filter { isFinished(jobs: $0.jobs, disposals: $0.disposals) }
        scopeWaiters.removeAll { isFinished(jobs: $0.jobs, disposals: $0.disposals) }
        for waiter in ready { waiter.continuation.resume() }
        if stopped, jobs.isEmpty, disposals.isEmpty {
            let waiters = shutdownWaiters; shutdownWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
    }

    private func isFinished(jobs jobIDs: Set<UUID>, disposals disposalIDs: Set<UUID>) -> Bool {
        jobIDs.allSatisfy { jobs[$0] == nil } && disposalIDs.allSatisfy { disposals[$0] == nil }
    }

    private func reserveCursor(for listing: ReaderListing, cancellation: ReaderCancellation) async throws {
        guard listing.cursorReservation == nil else { return }
        while true {
            try cancellation.check()
            do {
                listing.cursorReservation = try budget.reserve([.init(.cursor)], windowID: listing.binding.windowID)
                return
            } catch let error as ProjectResourceBudget.Failure {
                guard case .capacity(.cursor, let scope) = error else { throw Self.budgetError(error) }
                let victim = cursors.values.filter {
                    scope == .process || $0.cursor.binding.windowID == listing.binding.windowID
                }.min { $0.age < $1.age }
                guard let victim else { throw Self.budgetError(error) }
                cursors.removeValue(forKey: victim.cursor.id)
                let retired = retire([victim.listing])
                await disposeAll(retired)
            }
        }
    }

    private func dispose(_ listing: ReaderListing) async {
        await disposeAll(retire([listing]))
    }

    /// Register the whole batch synchronously, BEFORE any earlier queued-job or
    /// cursor close can suspend. Both global and scoped barriers see every root.
    private func retire(_ listings: [ReaderListing]) -> [Disposal] {
        listings.map { listing in
            let disposal = Disposal(listing: listing)
            disposals[disposal.id] = listing.binding
            return disposal
        }
    }

    private func disposeAll(_ retired: [Disposal]) async {
        for disposal in retired {
            await blockingExecutor.dispose(disposal.listing)
            disposals.removeValue(forKey: disposal.id)
            resumeShutdownIfFinished()
        }
    }

    private static func budgetError(_ error: Error) -> ProjectError {
        guard let failure = error as? ProjectResourceBudget.Failure,
              case .capacity(let resource, let scope) = failure else { return .permissionLost }
        switch resource {
        case .activeEnumeration: return scope == .window ? .windowEnumerationLimit : .globalEnumerationLimit
        case .queuedEnumeration: return scope == .window ? .windowQueueLimit : .globalQueueLimit
        case .cursor: return scope == .window ? .windowCursorLimit : .globalCursorLimit
        case .fileDescriptor: return .fileDescriptorLimit
        default: return .workBudgetExceeded
        }
    }
}
