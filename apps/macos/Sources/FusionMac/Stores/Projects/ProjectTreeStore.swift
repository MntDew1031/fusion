import Foundation
import FusionCore
import Observation

/// Presentation belongs to one immutable pane, never to the app-wide grant.
/// This store receives metadata only; it cannot read file contents or form URLs.
@MainActor
@Observable
final class ProjectTreeStore {
    struct Context: Equatable, Sendable {
        let profileID: LocalProfileID
        let grantID: ProjectGrantID
        let grantRevision: UInt64
        let rootIdentity: ProjectFileIdentity
    }

    enum Phase: Equatable {
        case closed, loading, loaded, partial, empty, cancelled
        case unavailable(ProjectError)
    }

    struct Directory {
        var entries: [ProjectEntry] = []
        var nextCursor: DirectoryCursor?
        var phase: Phase = .closed
    }

    struct Row: Identifiable {
        let entry: ProjectEntry
        let depth: Int
        var id: ProjectNodeID { entry.id }
    }

    typealias LeaseProvider = @Sendable () async throws -> any ProjectReaderRootLease
    let windowID: UUID
    let paneID: UUID
    private(set) var context: Context?
    private(set) var directories: [ProjectRelativePath: Directory] = [:]
    private(set) var expanded: Set<ProjectRelativePath> = []
    private(set) var selection: ProjectNodeID?
    private(set) var showHidden = false
    private(set) var isResetting = false
    private(set) var generation: UInt64 = 0
    private(set) var firstRootRowMilliseconds: Int64?

    @ObservationIgnored private let reader: any ProjectDirectoryReading
    @ObservationIgnored private let budget: ProjectResourceBudget
    @ObservationIgnored private var leaseProvider: LeaseProvider?
    @ObservationIgnored private var tasks: [ProjectRelativePath: Task<Void, Never>] = [:]
    // Presentation can drop a cancelled row immediately; real task ownership
    // lasts through lease acquisition, reader work and cursor cleanup.
    @ObservationIgnored private var inFlight: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var requests: [ProjectRelativePath: UUID] = [:]
    @ObservationIgnored private var retainedPages: [ProjectRelativePath: [ProjectResourceBudget.Reservation]] = [:]
    @ObservationIgnored private var includedExcluded: Set<ProjectRelativePath> = []
    @ObservationIgnored private var firstRootRequest: ContinuousClock.Instant?

    init(windowID: UUID, paneID: UUID, reader: any ProjectDirectoryReading, budget: ProjectResourceBudget) {
        self.windowID = windowID; self.paneID = paneID
        self.reader = reader; self.budget = budget
    }

    /// Called only after the window has successfully published the new grant.
    /// No enumeration occurs until openRoot() is explicitly requested.
    func setContext(_ next: Context?, leaseProvider: LeaseProvider?) async {
        await reset(next, leaseProvider: leaseProvider, joinOwnedWork: false)
    }

    private func reset(_ next: Context?, leaseProvider: LeaseProvider?, joinOwnedWork: Bool) async {
        generation &+= 1
        let expectedGeneration = generation
        isResetting = true
        let pending = Array(inFlight.values)
        invalidateAllRequests()
        if joinOwnedWork {
            await reader.quiesce(windowID: windowID, paneID: paneID)
            // A later reset may supersede presentation, but cannot make this
            // close abandon its captured pre-submit/worker/cleanup lifetimes.
            for task in pending { await task.value }
        } else {
            // Track the call before its actor hop, not only after the reader
            // has admitted a cancellation/disposal batch into its registry.
            let cleanupID = UUID()
            let cleanup = Task { [weak self, reader, windowID, paneID] in
                defer { self?.inFlight.removeValue(forKey: cleanupID) }
                await reader.cancel(windowID: windowID, paneID: paneID)
            }
            inFlight[cleanupID] = cleanup
            await cleanup.value
        }
        guard generation == expectedGeneration else { return }
        releasePages()
        directories.removeAll(); expanded.removeAll(); includedExcluded.removeAll()
        selection = nil; context = next; self.leaseProvider = leaseProvider
        firstRootRequest = nil; firstRootRowMilliseconds = nil
        isResetting = false
    }

    func close() async { await reset(nil, leaseProvider: nil, joinOwnedWork: true) }

    func openRoot() {
        guard !isResetting, context != nil else { return }
        expanded.insert(.root)
        if directories[.root]?.phase == nil || directories[.root]?.phase == .closed {
            load(.root, replacing: true)
        }
    }

    func recordFirstVisibleRootRow(_ entry: ProjectEntry) {
        guard firstRootRowMilliseconds == nil, let firstRootRequest,
              entry.id.relativePath.parent == .root, containsCurrent(entry) else { return }
        let delta = firstRootRequest.duration(to: .now).components
        firstRootRowMilliseconds = delta.seconds * 1_000 + delta.attoseconds / 1_000_000_000_000_000
    }

    /// A row must actually belong to this pane's currently loaded tree.
    @discardableResult
    func expand(_ entry: ProjectEntry, includingExcluded: Bool = false) -> Bool {
        guard !isResetting, contains(entry), entry.kind == .directory else { return false }
        if entry.isExcludedDirectory && !includingExcluded && !includedExcluded.contains(entry.id.relativePath) {
            return false
        }
        if entry.isExcludedDirectory { includedExcluded.insert(entry.id.relativePath) }
        expanded.insert(entry.id.relativePath)
        if directories[entry.id.relativePath] == nil || directories[entry.id.relativePath]?.phase == .closed {
            load(entry.id.relativePath, replacing: true)
        }
        return true
    }

    func select(_ entry: ProjectEntry?) {
        guard let entry else { selection = nil; return }
        if contains(entry) { selection = entry.id }
    }

    /// A value-only current-row check for separately consented content actions.
    /// Returning true does not grant a file read or produce an operation path.
    func containsCurrent(_ entry: ProjectEntry) -> Bool { !isResetting && contains(entry) }

    func collapse(_ path: ProjectRelativePath) async {
        let cursors = discardSubtree(path)
        await closeCursors(cursors)
    }

    private func discardSubtree(_ path: ProjectRelativePath) -> [DirectoryCursor] {
        let affected = Set(directories.keys.filter { Self.isWithin($0, path) })
            .union(requests.keys.filter { Self.isWithin($0, path) })
        // Invalidate before the first await, so late pages cannot be published.
        let cursors = affected.compactMap { directories[$0]?.nextCursor }
        for item in affected {
            requests.removeValue(forKey: item)
            tasks.removeValue(forKey: item)?.cancel()
            directories.removeValue(forKey: item)
            retainedPages.removeValue(forKey: item)?.forEach { $0.release() }
        }
        expanded = expanded.filter { !Self.isWithin($0, path) }
        includedExcluded = includedExcluded.filter { !Self.isWithin($0, path) }
        if let selection, Self.isWithin(selection.relativePath, path), selection.relativePath != path {
            self.selection = nil
        }
        return cursors
    }

    func continueScanning(_ path: ProjectRelativePath) {
        guard !isResetting, expanded.contains(path), directories[path]?.nextCursor != nil,
              tasks[path] == nil else { return }
        load(path, replacing: false)
    }

    /// Escape targets an actual load, not expansion or a dormant continuation.
    /// Root loading has no selectable row, so it is the fallback keyboard target.
    /// Retain useful rows; invalidate the exact request synchronously before any
    /// cursor close can suspend. Never cancel the pane-wide reader generation.
    @discardableResult
    func cancelKeyboardLoading() -> Bool {
        guard !isResetting else { return false }
        func isLoading(_ path: ProjectRelativePath) -> Bool {
            requests[path] != nil && directories[path]?.phase == .loading
        }
        let path: ProjectRelativePath
        if let selection, selection.grantID == context?.grantID,
           entry(for: selection.relativePath)?.kind == .directory, isLoading(selection.relativePath) {
            path = selection.relativePath
        } else if isLoading(.root) {
            path = .root
        } else { return false }

        requests.removeValue(forKey: path)
        tasks.removeValue(forKey: path)?.cancel()
        let cursor = directories[path]?.nextCursor
        directories[path]?.nextCursor = nil
        directories[path]?.phase = .cancelled
        if let cursor {
            // This captured registry token belongs only to the cancelled load.
            // A newer request/root may start while its idempotent close awaits.
            let cleanupID = UUID()
            inFlight[cleanupID] = Task { [weak self, reader] in
                defer { self?.inFlight.removeValue(forKey: cleanupID) }
                await reader.close(cursor)
            }
        }
        return true
    }

    func refresh(_ path: ProjectRelativePath) async {
        guard !isResetting, expanded.contains(path) else { return }
        // Keep useful existing rows until a replacement first page is accepted.
        requests.removeValue(forKey: path)
        tasks.removeValue(forKey: path)?.cancel()
        let cursor = directories[path]?.nextCursor
        directories[path]?.nextCursor = nil
        let expectedGeneration = generation
        let refreshID = UUID()
        requests[path] = refreshID
        // Closing the old cursor is part of this refresh request and must also
        // be cancellable before its replacement enumeration has started.
        directories[path, default: Directory()].phase = .loading
        if let cursor { await closeCursors([cursor]) }
        guard isCurrent(path, refreshID, expectedGeneration), expanded.contains(path) else { return }
        requests.removeValue(forKey: path)
        load(path, replacing: true)
    }

    func setShowHidden(_ visible: Bool) async {
        guard showHidden != visible else { return }
        showHidden = visible
        // An in-flight root transition owns its new context. Updating the
        // preference must not start a competing reset using the old context.
        guard !isResetting else { return }
        let currentContext = context
        let provider = leaseProvider
        let wasOpen = expanded.contains(.root)
        let expectedGeneration = generation &+ 1
        await setContext(currentContext, leaseProvider: provider)
        if generation == expectedGeneration, wasOpen { openRoot() }
    }

    /// Returns regular files currently loaded into this tree's directories.
    var loadedRegularFiles: [ProjectEntry] {
        guard !isResetting, context != nil else { return [] }
        return directories.values.flatMap { dir in
            dir.entries.filter { $0.kind == .regularFile && $0.fileIdentity != nil }
        }
    }

    var visibleRows: [Row] {
        guard expanded.contains(.root) else { return [] }
        var result: [Row] = []
        func append(_ path: ProjectRelativePath, depth: Int) {
            for entry in directories[path]?.entries ?? [] {
                result.append(Row(entry: entry, depth: depth))
                if expanded.contains(entry.id.relativePath) { append(entry.id.relativePath, depth: depth + 1) }
            }
        }
        append(.root, depth: 0)
        return result
    }

    /// Deterministic await hook for presentation tests, not polling the UI.
    func waitForPendingRequests() async {
        let pending = Array(tasks.values)
        for task in pending { await task.value }
    }

    private func closeCursors(_ cursors: [DirectoryCursor]) async {
        guard !cursors.isEmpty else { return }
        let cleanupID = UUID()
        let cleanup = Task { [weak self, reader] in
            defer { self?.inFlight.removeValue(forKey: cleanupID) }
            for cursor in cursors { await reader.close(cursor) }
        }
        inFlight[cleanupID] = cleanup
        await cleanup.value
    }

    private func load(_ path: ProjectRelativePath, replacing: Bool) {
        guard let context, let leaseProvider, !isResetting, tasks[path] == nil else { return }
        let identity: ProjectFileIdentity?
        if path == .root { identity = context.rootIdentity }
        else { identity = entry(for: path)?.fileIdentity }
        guard let identity else {
            directories[path, default: Directory()].phase = .unavailable(.directoryChanged)
            return
        }
        let requestID = UUID()
        let requestGeneration = generation
        let filter = ProjectDirectoryFilter(showHidden: showHidden,
            expandExcludedDirectories: includedExcluded.contains { Self.isWithin(path, $0) })
        let binding: ProjectCursorBinding
        do {
            binding = try ProjectCursorBinding(profileID: context.profileID, windowID: windowID, paneID: paneID,
                grantID: context.grantID, grantRevision: context.grantRevision, relativePath: path,
                directoryIdentity: identity, filter: filter, generation: requestGeneration)
        } catch {
            directories[path, default: Directory()].phase = .unavailable(.invalidRevision)
            return
        }
        let cursor = replacing ? nil : directories[path]?.nextCursor
        if path == .root && firstRootRequest == nil { firstRootRequest = .now }
        requests[path] = requestID
        directories[path, default: Directory()].phase = .loading
        let task = Task { [weak self, reader] in
            defer { self?.inFlight.removeValue(forKey: requestID) }
            do {
                let page: DirectoryPage
                if let cursor { page = try await reader.next(cursor, expecting: binding) }
                else {
                    let lease = try await leaseProvider()
                    guard !Task.isCancelled else { await lease.close(); throw CancellationError() }
                    // start takes ownership of this child lease, even on failure.
                    page = try await reader.start(root: lease, binding: binding)
                }
                guard let self, self.isCurrent(path, requestID, requestGeneration), !Task.isCancelled else {
                    if let cursor = page.nextCursor { await reader.close(cursor) }
                    return
                }
                await self.accept(page, expecting: binding, replacing: replacing, requestID: requestID)
            } catch {
                // Even an adapter that throws without consuming next()'s input
                // cannot strand the old cursor when presentation drops it.
                if let cursor { await reader.close(cursor) }
                guard let self, self.isCurrent(path, requestID, requestGeneration) else { return }
                self.directories[path, default: Directory()].phase =
                    (Task.isCancelled || error is CancellationError || error as? ProjectError == .cancelled)
                    ? .cancelled : .unavailable(Self.projectError(error))
                self.directories[path]?.nextCursor = nil
            }
            guard let self, self.isCurrent(path, requestID, requestGeneration) else { return }
            self.tasks.removeValue(forKey: path); self.requests.removeValue(forKey: path)
        }
        tasks[path] = task
        inFlight[requestID] = task
    }

    private func accept(_ page: DirectoryPage, expecting binding: ProjectCursorBinding,
                        replacing: Bool, requestID: UUID) async {
        let path = binding.relativePath
        do {
            guard page.binding == binding else { throw ProjectError.invalidPage }
            let previous = replacing ? [] : directories[path]?.entries ?? []
            guard Set(previous.map(\.id)).isDisjoint(with: page.entries.map(\.id)) else {
                throw ProjectError.directoryChanged
            }
            var reservation: ProjectResourceBudget.Reservation?
            if !page.entries.isEmpty {
                let bytes = page.entries.reduce(0) { total, entry in
                    total + entry.id.relativePath.components.reduce(0) { $0 + $1.bytes.count }
                        + entry.displayName.utf8.count
                }
                reservation = try budget.reserve([.init(.loadedNode, page.entries.count),
                    .init(.retainedNameByte, bytes)], windowID: windowID)
            }
            // No await between reservation, old-page release and publication.
            // Cursor closing follows publication, so retained visible rows are
            // never left unaccounted while another actor is being awaited.
            var obsoleteCursors: [DirectoryCursor] = []
            if replacing {
                retainedPages.removeValue(forKey: path)?.forEach { $0.release() }
                let descendants = directories.keys.filter { $0 != path && Self.isWithin($0, path) }
                for descendant in descendants { obsoleteCursors.append(contentsOf: discardSubtree(descendant)) }
            }
            if let reservation { retainedPages[path, default: []].append(reservation) }
            let entries = previous + page.entries
            directories[path] = Directory(entries: entries, nextCursor: page.nextCursor,
                phase: page.completeness == .partial ? .partial : (entries.isEmpty ? .empty : .loaded))
            if let selection, !visibleRows.contains(where: { $0.id == selection }) { self.selection = nil }
            for cursor in obsoleteCursors { await reader.close(cursor) }
        } catch {
            if isCurrent(path, requestID, binding.generation) {
                directories[path, default: Directory()].phase = .unavailable(Self.projectError(error))
                directories[path]?.nextCursor = nil
            }
            if let cursor = page.nextCursor { await reader.close(cursor) }
        }
    }

    private func entry(for path: ProjectRelativePath) -> ProjectEntry? {
        guard let parent = path.parent else { return nil }
        return directories[parent]?.entries.first { $0.id.relativePath == path }
    }

    private func contains(_ entry: ProjectEntry) -> Bool {
        entry.id.grantID == context?.grantID && self.entry(for: entry.id.relativePath) == entry
    }

    private func isCurrent(_ path: ProjectRelativePath, _ request: UUID, _ generation: UInt64) -> Bool {
        self.generation == generation && requests[path] == request && !isResetting
    }

    private func invalidateAllRequests() {
        requests.removeAll()
        for task in inFlight.values { task.cancel() }
        tasks.removeAll()
    }

    private func releasePages() {
        for pages in retainedPages.values { pages.forEach { $0.release() } }
        retainedPages.removeAll()
    }

    private static func isWithin(_ path: ProjectRelativePath, _ ancestor: ProjectRelativePath) -> Bool {
        path.components.starts(with: ancestor.components)
    }

    private static func projectError(_ error: Error) -> ProjectError {
        if let error = error as? ProjectError { return error }
        if case let ProjectResourceBudget.Failure.capacity(resource, scope) = error {
            switch resource {
            case .loadedNode: return scope == .window ? .windowNodeLimit : .globalNodeLimit
            case .retainedNameByte: return .retainedPayloadLimit
            default: return .pageEntryLimit
            }
        }
        return .permissionLost
    }
}
