import Foundation
import FusionCore

/// One Quick Open presentation owns one private metadata tree. The visible
/// Explorer is never expanded by this traversal. The existing tree/reader own
/// leases, cursors and retained-node budgets through their original cleanup.
@MainActor
final class ProjectQuickOpenDiscovery {
    enum Purpose: Equatable { case quickOpen, explorer, composerReference }
    enum Status: Equatable {
        case searching
        case complete
        case partial
        case unavailable(ProjectError)
    }

    struct Limits {
        let directories: Int
        let pages: Int
        let files: Int
        let depth: Int
        let duration: Duration

        static let standard = Limits(directories: 1_000, pages: 2_000,
            files: 10_000, depth: 10, duration: .seconds(5))
        static let repository = Limits(directories: 1_000, pages: 2_000,
            files: 12_000, depth: 32, duration: .seconds(30))
    }

    let selection: ProjectSelectionContext
    let purpose: Purpose
    let targetPaneID: UUID
    let tree: ProjectTreeStore
    private(set) weak var owner: ProjectWindowStore?
    private let leaseProvider: ProjectTreeStore.LeaseProvider
    private let showHidden: Bool
    private let ownerIsCurrent: @MainActor () -> Bool
    private let limits: Limits
    private let repositoryBudget: ProjectResourceBudget?
    private let repositoryService: (any ProjectRepositoryReadServing)?
    private var repositoryHits: [ProjectRepositorySearch.Hit] = []
    private var isRepositorySearch = false
    private var repositoryCloseTask: Task<Void, Never>?
    private var cancelRequestedAt: ContinuousClock.Instant?
    private var started = false
    private var revoked = false
    private var scanTask: Task<Void, Never>?
    private var retirementTask: Task<Void, Never>?
    private(set) var isSettled = false

    init(owner: ProjectWindowStore?, selection: ProjectSelectionContext, targetPaneID: UUID,
         tree: ProjectTreeStore, showHidden: Bool,
         leaseProvider: @escaping ProjectTreeStore.LeaseProvider,
         purpose: Purpose = .quickOpen,
         limits: Limits = .standard,
         repositoryBudget: ProjectResourceBudget? = nil,
         repositoryService: (any ProjectRepositoryReadServing)? = nil,
         ownerIsCurrent: @escaping @MainActor () -> Bool) {
        self.owner = owner; self.selection = selection; self.targetPaneID = targetPaneID; self.purpose = purpose
        self.tree = tree; self.showHidden = showHidden
        self.leaseProvider = leaseProvider; self.limits = limits
        self.ownerIsCurrent = ownerIsCurrent
        self.repositoryBudget = repositoryBudget
        self.repositoryService = repositoryService
    }

    var isCurrent: Bool { !revoked && ownerIsCurrent() }

    func contains(_ entry: ProjectEntry) -> Bool {
        guard isCurrent, entry.kind == .regularFile else { return false }
        return isRepositorySearch ? repositoryHits.contains(where: { $0.entry == entry }) : tree.containsCurrent(entry)
    }

    func contains(_ hit: ProjectRepositorySearch.Hit) -> Bool {
        isCurrent && isRepositorySearch && repositoryHits.contains(hit)
    }

    func start(publish: @escaping @MainActor ([ProjectEntry], Status) -> Void) {
        start(includingDirectories: false, publish: publish)
    }

    /// Legacy name discovery also serves the Quick Open palette.
    func start(includingDirectories: Bool, publish: @escaping @MainActor ([ProjectEntry], Status) -> Void) {
        guard !started, isCurrent else { return }
        started = true
        scanTask = Task { [self] in
            defer { scanTask = nil }
            let end = await walk(limits: limits, includingDirectories: includingDirectories, publishLegacy: publish)
            guard isCurrent, !Task.isCancelled else { return }
            publish(cappedResults(legacyResults(includingDirectories), includingDirectories: includingDirectories), end.legacyStatus)
        }
    }

    func startRepositorySearch(query: String, mode: ProjectRepositorySearch.Mode,
        publish: @escaping @MainActor ([ProjectRepositorySearch.Hit], ProjectRepositorySearch.Progress) -> Void) {
        guard !started, isCurrent, purpose == .explorer else { return }
        isRepositorySearch = true
        started = true
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.utf8.count <= 512 else {
            publish([], .init(status: .limited(.query), filesScanned: 0, bytesScanned: 0, elapsedMilliseconds: 0))
            return
        }
        guard !query.isEmpty, !query.contains("\0"), let budget = repositoryBudget,
              let service = repositoryService else {
            publish([], .init(status: .unavailable, filesScanned: 0, bytesScanned: 0, elapsedMilliseconds: 0))
            return
        }
        let began = ContinuousClock.now
        scanTask = Task { [self] in
            defer { scanTask = nil }
            var worker: ProjectRepositorySearch?
            var ownedLease: (any ProjectRepositoryReadLease)?
            var end: ProjectRepositorySearch.Status = .unavailable
            do {
                let authorization = try ProjectRepositoryReadAuthorization.explorerSearch(self)
                let lease = try await service.repositoryReadLease(authorization: authorization)
                try await lease.claim()
                ownedLease = lease
                try Task.checkCancellation()
                let search = ProjectRepositorySearch(request: .init(query: query, mode: mode),
                    lease: lease, budget: budget, began: began)
                worker = search
                let result = await walk(limits: .repository, includingDirectories: true, worker: search,
                                        publishRepository: publish)
                end = result.repositoryStatus
            } catch {}
            await closeRepositoryTree().value
            await ownedLease?.closeAfterDrain()
            guard isCurrent else { return }
            if Task.isCancelled { end = .cancelled }
            var progress = await worker?.progress(end) ?? .init(status: end, filesScanned: 0, bytesScanned: 0,
                                                               elapsedMilliseconds: Self.milliseconds(since: began))
            if end == .cancelled, let cancelRequestedAt {
                progress.cancelMilliseconds = Self.milliseconds(since: cancelRequestedAt)
            }
            guard isCurrent else { return }
            publish(repositoryHits, progress)
        }
    }

    func cancelRepositorySearch() {
        guard isRepositorySearch, isCurrent, let scanTask, cancelRequestedAt == nil else { return }
        cancelRequestedAt = .now
        scanTask.cancel()
        _ = closeRepositoryTree()
    }

    private func closeRepositoryTree() -> Task<Void, Never> {
        if let repositoryCloseTask { return repositoryCloseTask }
        let task = Task { [tree] in await tree.close() }
        repositoryCloseTask = task
        return task
    }

    private static func milliseconds(since stamp: ContinuousClock.Instant) -> Int64 {
        let delta = stamp.duration(to: .now).components
        return delta.seconds * 1_000 + delta.attoseconds / 1_000_000_000_000_000
    }

    private struct WalkResult {
        var firstError: ProjectError?
        var limited = false
        var stopped: ProjectRepositorySearch.Status?
        var legacyStatus: Status { firstError.map(Status.unavailable) ?? (limited ? .partial : .complete) }
        var repositoryStatus: ProjectRepositorySearch.Status {
            if let stopped { return stopped }
            if firstError != nil { return .incomplete }
            return limited ? .limited(.traversal) : .complete
        }
    }

    /// Both presenters use the same bounded metadata cursor walk. Repository
    /// search consumes only the new page on a worker and retains verified hits.
    private func walk(limits: Limits, includingDirectories: Bool,
                      worker: ProjectRepositorySearch? = nil,
                      publishLegacy: (@MainActor ([ProjectEntry], Status) -> Void)? = nil,
                      publishRepository: (@MainActor ([ProjectRepositorySearch.Hit], ProjectRepositorySearch.Progress) -> Void)? = nil)
        async -> WalkResult {
        var outcome = WalkResult()
        guard limits.directories > 0, limits.pages > 0, limits.files > 0,
              limits.depth > 0, limits.depth <= ProjectLimits.maximumPathDepth,
              limits.duration > .zero else { outcome.limited = true; return outcome }
        let context = ProjectTreeStore.Context(profileID: selection.profileID,
            grantID: selection.grantID, grantRevision: selection.grantRevision,
            rootIdentity: selection.rootIdentity)
        await tree.setContext(context, leaseProvider: leaseProvider)
        guard isCurrent, !Task.isCancelled else { return outcome }
        await tree.setShowHidden(showHidden)
        guard isCurrent, !Task.isCancelled else { return outcome }

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: limits.duration)
        var queue: [(ProjectRelativePath, ProjectEntry?)] = [(.root, nil)]
        var queued: Set<ProjectRelativePath> = [.root]
        var position = 0
        var pageCount = 0
        var visitedFiles = 0
        var nextRepositoryPublication = clock.now

        while position < queue.count {
            guard isCurrent, !Task.isCancelled else { return outcome }
            if clock.now >= deadline || pageCount >= limits.pages {
                outcome.limited = true
                break
            }
            let (path, entry) = queue[position]
            position += 1
            if let entry {
                guard tree.expand(entry) else { outcome.limited = true; continue }
            } else { tree.openRoot() }
            var consumed = 0
            while true {
                await tree.waitForPendingRequests()
                guard isCurrent, !Task.isCancelled else { return outcome }
                pageCount += 1
                guard let directory = tree.directories[path] else {
                    outcome.limited = true
                    break
                }
                if case .unavailable(let error) = directory.phase {
                    outcome.firstError = outcome.firstError ?? error
                    break
                }
                if directory.phase == .cancelled { outcome.limited = true; break }
                let children = Array(directory.entries.dropFirst(consumed))
                consumed = directory.entries.count
                let directories: [ProjectEntry]
                if let worker {
                    visitedFiles += children.lazy.filter { $0.kind == .regularFile }.count
                    guard visitedFiles <= limits.files else { outcome.limited = true; return outcome }
                    do {
                        let page = try await worker.scan(children, directory: path,
                            directoryIdentity: entry?.fileIdentity ?? selection.rootIdentity)
                        guard isCurrent, !Task.isCancelled else { return outcome }
                        if page.stop == .limited(.ignoreRules) { repositoryHits.removeAll() }
                        repositoryHits += page.matches
                        if let stop = page.stop { outcome.stopped = stop; return outcome }
                        // Keep hits immediately; only coalesce observable UI updates.
                        if let publishRepository, clock.now >= nextRepositoryPublication {
                            let progress = await worker.progress(.searching)
                            guard isCurrent, !Task.isCancelled else { return outcome }
                            nextRepositoryPublication = clock.now.advanced(by: .milliseconds(125))
                            publishRepository(repositoryHits, progress)
                        }
                        directories = page.directories
                    } catch {
                        if !Task.isCancelled { outcome.stopped = .incomplete }
                        return outcome
                    }
                } else {
                    directories = children.filter { $0.kind == .directory && !$0.isExcludedDirectory }
                }

                for child in directories {
                    guard child.fileIdentity != nil,
                          child.id.relativePath.components.count <= limits.depth,
                          queue.count < limits.directories else {
                        outcome.limited = true
                        continue
                    }
                    if queued.insert(child.id.relativePath).inserted {
                        queue.append((child.id.relativePath, child))
                    }
                }
                if let publishLegacy {
                    let results = legacyResults(includingDirectories)
                    publishLegacy(cappedResults(results, includingDirectories: includingDirectories), .searching)
                    if results.count >= limits.files {
                        outcome.limited = outcome.limited || results.count > limits.files ||
                            directory.nextCursor != nil || position < queue.count
                        return outcome
                    }
                }
                guard isCurrent, !Task.isCancelled else { return outcome }
                if clock.now >= deadline || pageCount >= limits.pages {
                    outcome.limited = outcome.limited || directory.nextCursor != nil || position < queue.count
                    return outcome
                }
                guard directory.nextCursor != nil else { break }
                tree.continueScanning(path)
            }
        }
        return outcome
    }

    private func legacyResults(_ includingDirectories: Bool) -> [ProjectEntry] {
        guard includingDirectories else { return tree.loadedRegularFiles }
        return tree.directories.values.flatMap(\.entries).filter {
            $0.kind == .directory || ($0.kind == .regularFile && $0.fileIdentity != nil)
        }
    }

    private func cappedResults(_ entries: [ProjectEntry], includingDirectories: Bool) -> [ProjectEntry] {
        guard includingDirectories, entries.count > limits.files else { return Array(entries.prefix(limits.files)) }
        return Array(entries.sorted {
            WorkspaceQuickOpenStore.compareRawPathComponents($0.id.relativePath.components,
                $1.id.relativePath.components) == .orderedAscending
        }.prefix(limits.files))
    }

    /// Synchronous revocation, followed by joining the original reader and scan.
    /// Returning a task never claims that cleanup has already completed.
    @discardableResult
    func retire() -> Task<Void, Never> {
        if let retirementTask { return retirementTask }
        revoked = true
        let original = scanTask
        original?.cancel()
        let task = Task { [self, tree] in
            if isRepositorySearch { await closeRepositoryTree().value }
            else { await tree.close() }
            await original?.value
            isSettled = true
        }
        retirementTask = task
        return task
    }

    func waitForScan() async { await scanTask?.value }
}
