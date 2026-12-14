import Darwin
import Foundation
import FusionCore

/// A picker-owned, ephemeral read lease. Revocation does not close an FD under a reader.
final class NativeMemoryGalaxySelection: @unchecked Sendable {
    let profileID: LocalProfileID
    let windowID: UUID
    let root: ProjectOpenedRoot
    let budget: ProjectResourceBudget
    let vaultTypes: Bool
    private let url: URL
    private let opener: any ProjectSelectedRootOpening
    private let scope: any SecurityScopedBookmarking
    private let scopeStarted: Bool
    private let scopeReservation: ProjectResourceBudget.Reservation
    private let lock = NSLock()
    private var revoked = false

    private init(url: URL, profileID: LocalProfileID, windowID: UUID, root: ProjectOpenedRoot,
                 budget: ProjectResourceBudget, opener: any ProjectSelectedRootOpening,
                 scope: any SecurityScopedBookmarking, scopeStarted: Bool,
                 scopeReservation: ProjectResourceBudget.Reservation, vaultTypes: Bool) {
        self.url = url; self.profileID = profileID; self.windowID = windowID; self.root = root
        self.budget = budget; self.opener = opener; self.scope = scope; self.scopeStarted = scopeStarted
        self.scopeReservation = scopeReservation; self.vaultTypes = vaultTypes
    }

    static func open(_ url: URL, profileID: LocalProfileID, windowID: UUID,
                     budget: ProjectResourceBudget = ProjectResourceBudget(),
                     opener: any ProjectSelectedRootOpening = ProjectSelectedRootOpener(),
                     scope: any SecurityScopedBookmarking = SecurityScopedBookmarks(),
                     vaultTypes: Bool = false) throws -> Self {
        let reservation = try budget.reserve([.init(.rootScope)], windowID: windowID)
        let started = scope.start(url)
        do {
            let root = try opener.open(url, budget: budget)
            return Self(url: url, profileID: profileID, windowID: windowID, root: root, budget: budget,
                        opener: opener, scope: scope, scopeStarted: started, scopeReservation: reservation,
                        vaultTypes: vaultTypes)
        } catch {
            if started { scope.stop(url) }; reservation.release()
            throw NativeMemoryGalaxyError.unsafeRoot
        }
    }

    func revoke() { lock.withLock { revoked = true } }
    func validate() throws {
        guard !lock.withLock({ revoked }) else { throw NativeMemoryGalaxyError.cancelled }
        try opener.validate(url, opened: root, budget: budget)
        guard !lock.withLock({ revoked }) else { throw NativeMemoryGalaxyError.cancelled }
    }

    /// Editor admission remains limited to the existing Fusion-managed scopes.
    static func supportsVaultNote(_ path: String) -> Bool {
        let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let scope = components.first, NativeMemoryVault.scopes.contains(scope),
              path.utf8.count <= NativeMemoryVault.maximumScopedPathBytes,
              components.count >= (scope == "workspaces" ? 3 : 2),
              scope != "workspaces" || NativeMemoryVault.validWorkspaceKey(components[1][...])
        else { return false }
        return (try? NativeMemoryGalaxySnapshotReader.validatePath(components, directory: false, vaultTypes: true)) != nil
    }
    /// The caller rechecks presentation authority before the external-app handoff.
    func validatedNoteURL(relativePath: String) throws -> URL {
        try validate()
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let io = ProjectContentPOSIXFileSystem()
        if vaultTypes, let scope = components.first {
            guard NativeMemoryVault.scopes.contains(scope),
                  components.count >= (scope == "workspaces" ? 3 : 2),
                  scope != "workspaces" || NativeMemoryVault.validWorkspaceKey(components[1][...])
            else { throw NativeMemoryGalaxyError.unsafeRoot }
        }
        try NativeMemoryGalaxySnapshotReader.validatePath(components, directory: false, vaultTypes: vaultTypes)
        let activity = try budget.reserve([.init(.activeContentRead)], windowID: windowID)
        defer { activity.release() }
        var parent = root.descriptor
        var opened: [(Int32, ProjectResourceBudget.Reservation)] = []
        var witnesses: [(Int32, Data, ProjectContentMetadata)] = []
        defer { for (fd, slot) in opened.reversed() { io.close(fd); slot.release() } }
        for (index, component) in components.enumerated() {
            if Task.isCancelled { throw NativeMemoryGalaxyError.cancelled }
            let name = Data(component.utf8)
            let expected = try io.metadata(at: name, in: parent)
            let leaf = index == components.count - 1
            guard expected.identity.device == root.identity.device,
                  leaf ? expected.identity.fileType == S_IFREG && expected.linkCount == 1 : expected.identity.isDirectory else {
                throw NativeMemoryGalaxyError.unsafeRoot
            }
            let slot = try budget.reserve([.init(.fileDescriptor)])
            let fd: Int32
            do {
                if leaf { fd = try io.openFile(at: name, in: parent) }
                else { fd = try io.openDirectory(at: name, in: parent) }
            }
            catch { slot.release(); throw error }
            opened.append((fd, slot))
            guard try io.metadata(of: fd) == expected, try io.isLocalAPFS(fd) else { throw NativeMemoryGalaxyError.stale }
            witnesses.append((parent, name, expected)); parent = fd
        }
        for (parent, name, expected) in witnesses {
            guard try io.metadata(at: name, in: parent) == expected else { throw NativeMemoryGalaxyError.stale }
        }
        try validate()
        if Task.isCancelled { throw NativeMemoryGalaxyError.cancelled }
        return components.reduce(url) { $0.appendingPathComponent($1) }
    }

    deinit { root.close(); if scopeStarted { scope.stop(url) }; scopeReservation.release() }
}

/// Cancellation owns the physical child independently of the MainActor caller.
final class NativeMemoryGalaxyOperation: @unchecked Sendable {
    let deadline: ContinuousClock.Instant
    private let lock = NSLock()
    private var cancelled = false
    private var process: NativeOwnedDuplexProcess?
    private var admission: NativeOwnedDuplexProcess.Admission?
    private var chargedReadBytes = 0
    let maximumReadBytes: Int
    init(deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(NativeMemoryGalaxyLimits.deadlineSeconds)),
         maximumReadBytes: Int = NativeMemoryGalaxyLimits.maximumReadBytes) {
        self.deadline = deadline
        self.maximumReadBytes = min(max(0, maximumReadBytes), NativeMemoryGalaxyLimits.maximumReadBytes)
    }
    func check() throws {
        if lock.withLock({ cancelled }) { throw NativeMemoryGalaxyError.cancelled }
        if ContinuousClock.now >= deadline { cancel(); throw NativeMemoryGalaxyError.deadline }
        if Task.isCancelled { cancel(); throw NativeMemoryGalaxyError.cancelled }
    }
    /// Reserve before the syscall. A throwing read retains its full charge because
    /// the caller has no trustworthy returned-byte count on that path.
    func reserveRead(maximum: Int) throws -> Int {
        try check()
        return try lock.withLock {
            guard maximum > 0, !cancelled else { throw NativeMemoryGalaxyError.cancelled }
            let count = min(maximum, max(0, maximumReadBytes - chargedReadBytes))
            guard count > 0 else { throw NativeMemoryGalaxyError.tooLarge }
            chargedReadBytes += count
            return count
        }
    }
    func completeRead(requested: Int, actual: Int) throws {
        try lock.withLock {
            guard actual >= 0, actual <= requested else {
                // A broken injected IO implementation cannot silently under-account.
                if actual > requested {
                    let (charged, overflow) = chargedReadBytes.addingReportingOverflow(actual - requested)
                    chargedReadBytes = overflow ? Int.max : charged
                }
                throw NativeMemoryGalaxyError.invalidSnapshot
            }
            chargedReadBytes -= requested - actual
        }
    }
    var rawReadBytes: Int { lock.withLock { chargedReadBytes } }

    /// A retry is a fresh, serial capture. Its read ceiling resets while the
    /// operation retains the same cancellation state, runtime owner and deadline.
    func resetReadBudgetForRetry() throws {
        try check()
        lock.withLock { chargedReadBytes = 0 }
    }

    func attachAdmission(_ admission: NativeOwnedDuplexProcess.Admission) {
        let stop = lock.withLock { self.admission = admission; return cancelled }
        if stop { admission.cancel() }
    }
    func attach(_ process: NativeOwnedDuplexProcess) {
        let stop = lock.withLock { self.process = process; return cancelled }
        if stop { process.cancel() }
    }
    func cancel() {
        let owned = lock.withLock { cancelled = true; return (admission, process) }
        owned.0?.cancel(); owned.1?.cancel()
    }
    static func isPhysicallySettled(_ snapshot: NativeOwnedDuplexProcess.Snapshot) -> Bool {
        snapshot.cleanup == .settled && snapshot.process == .confirmed && snapshot.stdinClosed && snapshot.readersClosed
    }
    var physicallySettled: Bool {
        let owned = lock.withLock { process }
        return owned.map { Self.isPhysicallySettled($0.snapshot) } ?? true
    }
}
