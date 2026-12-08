import AppKit
import Darwin
import Foundation
import FusionCore

/// A fresh picker result. Repository output cannot construct this authority.
struct NativeGitWorktreeDestinationSelection: Sendable {
    let id = UUID()
    let url: URL
    fileprivate init(url: URL) { self.url = url }
    static func fixtureForTesting(_ url: URL) -> Self { Self(url: url) }
}

@MainActor
final class NativeGitWorktreeFolderPicker {
    private weak var window: NSWindow?
    private var panel: NSOpenPanel?
    func attach(window: NSWindow) { self.window = window }
    func cancel() { panel?.cancel(nil) }
    var isAvailable: Bool { window != nil && panel == nil }

    func chooseFolder(matching entry: NativeGitWorktreeSnapshot.Entry?, opening: Bool) async -> NativeGitWorktreeDestinationSelection? {
        guard let window, panel == nil else { return nil }
        let panel = NSOpenPanel()
        self.panel = panel
        panel.title = entry == nil ? "Create Worktree" : opening ? "Open Worktree" : "Remove Worktree"
        panel.message = entry.map { "Choose the exact worktree folder \($0.folderLabel)." } ?? "Choose an empty folder for the new worktree."
        panel.prompt = entry == nil ? "Use Folder" : "Choose Worktree"
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.allowsMultipleSelection = false; panel.canCreateDirectories = entry == nil
        panel.resolvesAliases = false; panel.treatsFilePackagesAsDirectories = false
        return await withCheckedContinuation { continuation in
            panel.beginSheetModal(for: window) { [weak self, weak panel] response in
                MainActor.assumeIsolated {
                    guard let self, let panel, self.panel === panel else {
                        continuation.resume(returning: nil); return
                    }
                    self.panel = nil
                    guard response == .OK, panel.urls.count == 1, let url = panel.urls.first else {
                        continuation.resume(returning: nil); return
                    }
                    continuation.resume(returning: NativeGitWorktreeDestinationSelection(url: url))
                }
            }
        }
    }
}

/// The operation retains this owner until its original child and workers drain.
/// The grant never follows `.git` or changes the selected folder itself.
final class NativeGitWorktreeDestinationGrant: @unchecked Sendable {
    enum Failure: Error { case changed, notEmpty, scopeUnavailable, closed, overlap }
    let id: UUID
    let url: URL
    let descriptor: Int32
    let identity: ProjectDescriptorIdentity
    private let root: ProjectOpenedRoot
    private let budget: ProjectResourceBudget
    private let scopeReservation: ProjectResourceBudget.Reservation
    private let scoped: Bool
    private let lock = NSLock()
    private var closed = false, claimed = false

    init(selection: NativeGitWorktreeDestinationSelection, budget: ProjectResourceBudget,
         unscopedFixtureForTesting: Bool = false) throws {
        id = selection.id; url = selection.url; self.budget = budget
        guard !url.path.utf8.contains(10), !url.path.utf8.contains(13) else { throw Failure.changed }
        scopeReservation = try budget.reserve([.init(.rootScope)])
        scoped = !unscopedFixtureForTesting
        guard !scoped || url.startAccessingSecurityScopedResource() else {
            scopeReservation.release(); throw Failure.scopeUnavailable
        }
        do {
            root = try ProjectSelectedRootOpener().open(url, budget: budget)
            descriptor = root.descriptor; identity = root.identity
        } catch {
            if scoped { url.stopAccessingSecurityScopedResource() }
            scopeReservation.release(); throw error
        }
    }

    func claim() throws {
        try lock.withLock {
            guard !closed, !claimed else { throw Failure.closed }
            claimed = true
        }
    }

    func validate() throws {
        try lock.withLock {
            guard !closed else { throw Failure.closed }
            try ProjectSelectedRootOpener().validate(url, opened: root, budget: budget)
        }
    }

    func requireDisjoint(from repository: URL) throws {
        try validate()
        try NativeGitReadSandbox.validateDirectory(repository)
        var sourceStat = stat()
        guard lstat(repository.path, &sourceStat) == 0 else { throw Failure.changed }
        let sourceIdentity = try ProjectDescriptorIdentity(metadata: sourceStat)
        for (start, forbidden) in [(url, sourceIdentity), (repository, identity)] {
            var current = start
            while true {
                var value = stat()
                guard lstat(current.path, &value) == 0,
                      value.st_mode & S_IFMT == S_IFDIR else { throw Failure.changed }
                guard try ProjectDescriptorIdentity(metadata: value) != forbidden else { throw Failure.overlap }
                if current.path == "/" { break }
                current.deleteLastPathComponent()
            }
        }
    }

    func requireEmpty() throws {
        try lock.withLock {
            guard !closed else { throw Failure.closed }
            try ProjectSelectedRootOpener().validate(url, opened: root, budget: budget)
            let reservation = try budget.reserve([.init(.fileDescriptor)])
            defer { reservation.release() }
            let fd = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw Failure.changed }
            guard let stream = fdopendir(fd) else { Darwin.close(fd); throw Failure.changed }
            defer { closedir(stream) }
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    guard errno == 0 else { throw Failure.changed }
                    break
                }
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
                }
                guard name == "." || name == ".." else { throw Failure.notEmpty }
            }
            try ProjectSelectedRootOpener().validate(url, opened: root, budget: budget)
        }
    }

    /// Call only after physical settlement, including failed/cancelled attempts.
    func closeAfterDrain() {
        lock.withLock {
            guard !closed else { return }
            closed = true
            root.close()
            if scoped { url.stopAccessingSecurityScopedResource() }
            scopeReservation.release()
        }
    }
}
