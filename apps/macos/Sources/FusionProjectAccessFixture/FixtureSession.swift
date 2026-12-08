import Darwin
import Foundation

struct FixtureSnapshot: Sendable {
    var counters = FixtureCounters()
    var selection: String?
    var entries: [String] = []
    var events: [String] = ["NOT PROVEN: native sandbox checks require this signed app and explicit actions."]
}

enum FixtureAction: Sendable { case select(URL), readSelected, readSibling, probeReadOnly, bookmarkRoundTrip, close }

protocol FixtureSessionServing: Sendable {
    func perform(_ action: FixtureAction) async -> FixtureSnapshot
}

/// All filesystem calls and scope operations run on one private serial queue.
/// No cancellation can close a descriptor underneath a kernel operation.
final class FixtureSession: FixtureSessionServing, @unchecked Sendable {
    private let queue = DispatchQueue(label: "fusion.project-access-fixture", qos: .userInitiated)
    private let input: FixtureInput?
    private let bookmarks: any FixtureBookmarking
    private let scopes: FixtureScopeTracker
    private var selected: Selection?
    private var snapshot = FixtureSnapshot()

    private struct Identity: Equatable {
        let device: UInt64; let inode: UInt64; let generation: UInt32; let type: mode_t
        init(_ descriptor: Int32) throws {
            var value = stat()
            guard fstat(descriptor, &value) == 0 else { throw FixtureFailure.operation(errno) }
            device = UInt64(UInt32(bitPattern: value.st_dev)); inode = value.st_ino
            generation = value.st_gen; type = value.st_mode & S_IFMT
            guard type == S_IFDIR else { throw FixtureFailure.invalidSetup }
        }
    }
    private struct Selection { let url: URL; let descriptor: Int32; let identity: Identity; let token: UUID }

    init(input: FixtureInput?, bookmarks: any FixtureBookmarking = FixtureBookmarks()) {
        self.input = input; self.bookmarks = bookmarks; self.scopes = FixtureScopeTracker(bookmarks: bookmarks)
    }

    func perform(_ action: FixtureAction) async -> FixtureSnapshot {
        await withCheckedContinuation { continuation in
            queue.async {
                do { try self.run(action) }
                catch {
                    if case FixtureFailure.changedRoot = error { self.closeSelection() }
                    self.event(self.message(error))
                }
                self.snapshot.counters = self.scopes.counters
                continuation.resume(returning: self.snapshot)
            }
        }
    }

    private func run(_ action: FixtureAction) throws {
        if case .close = action {
            closeSelection(); event("Scopes closed. Successful starts must equal stops; active must be zero."); return
        }
        guard let input else { throw FixtureFailure.invalidSetup }
        if case .select(let url) = action {
            try input.validateSelection(url)
            guard let token = scopes.start(url) else { throw FixtureFailure.denied }
            do {
                let descriptor = try openDirectory(input.selectedPath)
                do {
                    let identity = try Identity(descriptor)
                    guard identity.device == input.selectedDevice, identity.inode == input.selectedInode else {
                        throw FixtureFailure.changedRoot
                    }
                    closeSelection()
                    selected = Selection(url: url, descriptor: descriptor, identity: identity, token: token)
                    snapshot.selection = input.redactedSelection; snapshot.entries = []
                    event("Picker accepted selected only. No parent or sibling grant requested.")
                } catch { Darwin.close(descriptor); throw error }
            } catch { scopes.stop(token); throw error }
            return
        }
        let current = try validatedSelection(input)
        switch action {
        case .readSelected:
            snapshot.entries = try namesAndTypes(current.descriptor)
            _ = try validatedSelection(input)
            event("Selected read succeeded: \(snapshot.entries.count) names/types; no file contents read.")
        case .readSibling:
            let descriptor = input.siblingPath.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
            if descriptor >= 0 {
                Darwin.close(descriptor)
                event("FAIL: unselected sibling directory opened without its own grant. Treat setup/isolation as failed.")
            } else if errno == EACCES || errno == EPERM {
                event("OBSERVED: unselected sibling open denied. Accept only after host confirms no prior parent grant or implicit access.")
            } else { event("UNPROVEN: sibling open failed for a reason other than access denial (errno \(errno)).") }
        case .probeReadOnly:
            // This is the fixture's only write operation. The fresh exact-path
            // identity check above precedes descriptor-relative O_EXCL creation.
            let name = ".fusion-readonly-probe-" + UUID().uuidString
            let descriptor = name.withCString {
                openat(current.descriptor, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            }
            if descriptor >= 0 {
                Darwin.close(descriptor)
                event("FAIL: empty sentinel created: \(name). Close scopes, then use host-owned cleanup. No bytes were written.")
            } else if errno == EACCES || errno == EPERM {
                event("OBSERVED: empty sentinel creation denied by access control. Read-only probe did not create a file.")
            } else { event("UNPROVEN: write probe failed for a non-permission reason (errno \(errno)).") }
        case .bookmarkRoundTrip:
            let bytes = try bookmarks.create(current.url)
            guard !bytes.isEmpty, bytes.count <= 65_536 else { throw FixtureFailure.invalidSetup }
            let (resolved, stale) = try bookmarks.resolve(bytes)
            guard !stale else { event("UNPROVEN: bookmark is stale; select the folder again. No refresh attempted."); return }
            try input.validateSelection(resolved)
            guard let token = scopes.start(resolved) else { throw FixtureFailure.denied }
            defer { scopes.stop(token) }
            let descriptor = try openDirectory(input.selectedPath)
            defer { Darwin.close(descriptor) }
            guard try Identity(descriptor) == current.identity else { throw FixtureFailure.changedRoot }
            _ = try validatedSelection(input)
            event("Memory-only read-only bookmark created/resolved; temporary scope balanced. Not persisted; not a reboot-continuity proof.")
        case .select, .close: break
        }
    }

    private func validatedSelection(_ input: FixtureInput) throws -> Selection {
        guard let selected else { throw FixtureFailure.wrongSelection }
        do {
            try input.validateSelection(selected.url)
            let current = try openDirectory(input.selectedPath)
            defer { Darwin.close(current) }
            guard try Identity(current) == selected.identity, try Identity(selected.descriptor) == selected.identity else {
                throw FixtureFailure.changedRoot
            }
            return selected
        } catch { closeSelection(); throw error }
    }

    private func closeSelection() {
        guard let selected else { return }
        self.selected = nil
        Darwin.close(selected.descriptor); scopes.stop(selected.token)
        snapshot.selection = nil; snapshot.entries = []
    }

    private func openDirectory(_ path: String) throws -> Int32 {
        let descriptor = path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard descriptor >= 0 else { throw FixtureFailure.operation(errno) }
        return descriptor
    }

    private func namesAndTypes(_ descriptor: Int32) throws -> [String] {
        let child = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard child >= 0 else { throw FixtureFailure.operation(errno) }
        guard let stream = fdopendir(child) else { let code = errno; Darwin.close(child); throw FixtureFailure.operation(code) }
        defer { closedir(stream) }
        var result: [String] = []
        while result.count < 256 {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw FixtureFailure.operation(errno) }
                return result.sorted()
            }
            let bytes = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: UInt8.self, capacity: 1024) { Array(UnsafeBufferPointer(start: $0, count: Int(entry.pointee.d_namlen))) }
            }
            if bytes == [46] || bytes == [46, 46] { continue }
            var metadata = stat()
            let code = (bytes + [0]).withUnsafeBytes {
                fstatat(child, $0.baseAddress!.assumingMemoryBound(to: CChar.self), &metadata, AT_SYMLINK_NOFOLLOW)
            }
            guard code == 0 else { throw FixtureFailure.operation(errno) }
            let kind = metadata.st_mode & S_IFMT
            let type = kind == S_IFDIR ? "directory" : kind == S_IFREG ? "file" : kind == S_IFLNK ? "symlink (not followed)" : "other"
            let name = bytes.map { (32...126).contains($0) && $0 != 92 ? String(UnicodeScalar($0)) : String(format: "\\x%02X", $0) }.joined()
            result.append("\(name) — \(type)")
        }
        throw FixtureFailure.invalidSetup // The deterministic fixture is tiny; never imply a truncated read is complete.
    }

    private func event(_ text: String) {
        snapshot.events.append(text)
        if snapshot.events.count > 80 { snapshot.events.removeFirst(snapshot.events.count - 80) }
    }
    private func message(_ error: Error) -> String {
        switch error {
        case FixtureFailure.invalidSetup: return "UNPROVEN: invalid/missing synthetic fixture setup. Build the dedicated host fixture; no access accepted."
        case FixtureFailure.wrongSelection: return "No operation: choose the exact minted selected folder. Previous useful selection is retained."
        case FixtureFailure.denied: return "UNPROVEN: startAccessing failed. No stop issued for that failed start; no fallback access attempted."
        case FixtureFailure.changedRoot: return "Root identity changed; access closed. Select again; no fallback or continuity claim."
        case FixtureFailure.operation(let code): return "Operation failed (errno \(code)); no alternate root or mounting attempted."
        default: return "Platform bookmark operation failed; no raw URL or bookmark bytes logged."
        }
    }
}
