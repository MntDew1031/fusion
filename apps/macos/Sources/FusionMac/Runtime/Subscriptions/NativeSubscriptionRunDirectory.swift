import Darwin
import Foundation
import OSLog

/// Disposable vendor state only. The account namespace lease serializes recovery and creation.
final class NativeSubscriptionRunDirectory: @unchecked Sendable {
    struct ProcessIdentity: Codable, Equatable, Sendable {
        let pid: Int32
        let seconds: UInt64
        let microseconds: UInt64
        let executable: String
    }
    enum Observation: Equatable { case absent, running(ProcessIdentity), unknown }
    struct Record: Codable {
        let version: Int
        let owner: ProcessIdentity
        let executable: String
        var child: ProcessIdentity?
        var attested: Bool
        var processGroup: Bool
    }
    struct Summary: Equatable { var directories = 0; var bytes: Int64 = 0 }
    enum Failure: Error { case unavailable, changed, liveOrUnknown }
    static let recordName = ".fusion-process.json"
    private let lock = NSLock()
    let root: URL
    private let descriptor: Int32
    private let identity: stat
    private var record: Record
    private var removed = false

    init(root: URL, executable: URL, processGroup: Bool = false) throws {
        let descriptor = try Self.openDirectory(root)
        do { guard try Self.entries(descriptor).isEmpty else { throw Failure.changed } }
        catch { close(descriptor); throw error }
        var identity = stat()
        guard fstat(descriptor, &identity) == 0,
              case .running(let owner) = Self.observe(getpid()) else {
            close(descriptor); throw Failure.unavailable
        }
        self.root = root; self.descriptor = descriptor; self.identity = identity
        record = Record(version: 1, owner: owner, executable: executable.path, child: nil, attested: false, processGroup: processGroup)
        do { try writeRecord() }
        catch {
            try? Self.remove(root, descriptor: descriptor, identity: identity)
            close(descriptor); throw error
        }
    }
    deinit { close(descriptor) }

    /// Called while the wrapper waits for its parent-admission byte, before vendor SETEXEC.
    func recordChildLaunch(pid: pid_t) throws {
        try lock.withLock {
            guard !removed, record.child == nil, case .running(let child) = Self.observe(pid) else { throw Failure.unavailable }
            record.child = child
            try writeRecord()
        }
    }
    /// Called after code-signature attestation while the replacement image remains suspended.
    func persistChild(pid: pid_t, executable: URL) throws {
        try lock.withLock {
            guard !removed, executable.path == record.executable,
                  case .running(let child) = Self.observe(pid), child.executable == executable.path,
                  record.child.map({ $0.pid == child.pid && $0.seconds == child.seconds && $0.microseconds == child.microseconds }) ?? true
            else { throw Failure.changed }
            record.child = child; record.attested = true
            try writeRecord()
        }
    }
    func removeAfterOwnedDrain() -> NativeRuntimeCleanupState {
        lock.withLock {
            if removed { return .settled }
            do {
                try Self.remove(root, descriptor: descriptor, identity: identity)
                removed = true
                return .settled
            } catch { return .ownershipUnknown }
        }
    }
    private func writeRecord() throws {
        try Self.check(root, identity: identity)
        let data = try JSONEncoder().encode(record)
        let temporary = ".fusion-process.pending"
        let fd = openat(descriptor, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.unavailable }
        var success = false
        defer { if !success { unlinkat(descriptor, temporary, 0) } }
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        let synced = fsync(fd), closed = close(fd)
        guard written == data.count, synced == 0, closed == 0,
              renameat(descriptor, temporary, descriptor, Self.recordName) == 0, fsync(descriptor) == 0 else { throw Failure.unavailable }
        success = true
    }

    /// No directory contents are read except the bounded Fusion-authored lease. Logs contain totals only.
    static func sweep(runsRoot: URL, executable: URL) throws -> Summary {
        try sweep(runsRoot: runsRoot, matchesExecutable: { $0 == executable.path })
    }

    static func sweep(runsRoot: URL, vendor: NativeVendorExec.Vendor) throws -> Summary {
        try sweep(runsRoot: runsRoot, matchesExecutable: { vendor.contains($0) })
    }

    private static func sweep(runsRoot: URL, matchesExecutable: (String) -> Bool) throws -> Summary {
        var metadata = stat()
        if lstat(runsRoot.path, &metadata) != 0, errno == ENOENT { return Summary() }
        let rootFD = try openDirectory(runsRoot)
        defer { close(rootFD) }
        let names = try entries(rootFD)
        var candidates: [(URL, Int32, stat)] = []
        defer { candidates.forEach { close($0.1) } }
        var total = Summary()
        for name in names {
            guard UUID(uuidString: name) != nil else { throw Failure.changed }
            let url = runsRoot.appendingPathComponent(name, isDirectory: true)
            let fd = try openDirectory(url)
            var info = stat()
            guard fstat(fd, &info) == 0 else { close(fd); throw Failure.unavailable }
            candidates.append((url, fd, info))
        }
        // First prove every candidate safe; no partial deletion on uncertain inventory.
        for (_, fd, _) in candidates {
            let record = try readRecord(fd)
            if let record {
                guard record.version == 1, matchesExecutable(record.executable),
                      !record.attested || record.child?.executable == record.executable else { throw Failure.changed }
                guard try isGone(record.owner) else { throw Failure.liveOrUnknown }
                if let child = record.child {
                    switch observe(child.pid) {
                    case .absent: break
                    case .unknown: throw Failure.liveOrUnknown
                    case .running(let current):
                        // A provisional record may have captured the wrapper before exec. Only the
                        // exact PID/start now running the expected vendor may be signalled.
                        guard current.pid == child.pid, current.seconds == child.seconds,
                              current.microseconds == child.microseconds, current.executable == record.executable,
                              terminateExact(current) else { throw Failure.liveOrUnknown }
                    }
                    if record.processGroup, try groupHasLiveMembers(child.pid) { throw Failure.liveOrUnknown }
                } else {
                    guard try noPossibleLegacyProcess(matchesExecutable) else { throw Failure.liveOrUnknown }
                }
            } else {
                guard try noPossibleLegacyProcess(matchesExecutable) else { throw Failure.liveOrUnknown }
            }
            total.directories += 1
            total.bytes += try byteCount(fd)
        }
        if total.directories > 0 {
            Logger(subsystem: "com.obsidian-raven.fusion.mac.app", category: "SubscriptionCleanup")
                .notice("disposable-run-sweep directories=\(total.directories, privacy: .public) bytes=\(total.bytes, privacy: .public)")
        }
        for (url, fd, info) in candidates { try remove(url, descriptor: fd, identity: info) }
        return total
    }

    static func observe(_ pid: pid_t) -> Observation {
        guard pid > 1 else { return .unknown }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else {
            return errno == ESRCH ? .absent : .unknown
        }
        if info.pbi_status == SZOMB { return .absent }
        guard info.pbi_uid == geteuid() else { return .unknown }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return .unknown }
        var again = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &again, size) == size,
              info.pbi_start_tvsec == again.pbi_start_tvsec, info.pbi_start_tvusec == again.pbi_start_tvusec else { return .unknown }
        return .running(ProcessIdentity(pid: pid, seconds: info.pbi_start_tvsec,
            microseconds: info.pbi_start_tvusec, executable: String(cString: path)))
    }
    private static func isGone(_ identity: ProcessIdentity) throws -> Bool {
        switch observe(identity.pid) {
        case .absent: return true
        case .running(let current): return current.seconds != identity.seconds || current.microseconds != identity.microseconds
        case .unknown: throw Failure.liveOrUnknown
        }
    }
    private static func signalExact(_ child: ProcessIdentity, signal: Int32) -> Bool {
        var port = mach_port_name_t(MACH_PORT_NULL)
        guard task_name_for_pid(mach_task_self_, child.pid, &port) == KERN_SUCCESS else { return false }
        defer { mach_port_deallocate(mach_task_self_, port) }
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &token) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(port, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        guard result == KERN_SUCCESS, token.val.5 == UInt32(child.pid),
              observe(child.pid) == .running(child) else { return false }
        // The kernel checks the audit token's PID generation; there is no PID-only fallback.
        return proc_signal_with_audittoken(&token, signal) == 0
    }
    private static func terminateExact(_ child: ProcessIdentity) -> Bool {
        for signal in [SIGTERM, SIGKILL] {
            guard signalExact(child, signal: signal) else { return observe(child.pid) == .absent }
            let deadline = ContinuousClock.now.advanced(by: .seconds(1))
            while ContinuousClock.now < deadline {
                let state = observe(child.pid)
                if state == .absent { return true }
                if case .running(let current) = state, current != child { return false }
                // A task can lose its executable mapping just before it becomes a zombie.
                usleep(10_000)
            }
        }
        return observe(child.pid) == .absent
    }
    private static func groupHasLiveMembers(_ group: pid_t) throws -> Bool {
        for pid in try userProcesses() where pid > 1 {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) != size {
                if errno == ESRCH { continue }
                throw Failure.liveOrUnknown
            }
            if info.pbi_pgid == UInt32(group), info.pbi_status != SZOMB { return true }
        }
        return false
    }
    private static func userProcesses() throws -> [pid_t] {
        let required = proc_listpids(UInt32(PROC_UID_ONLY), geteuid(), nil, 0)
        guard required > 0 else { throw Failure.unavailable }
        var pids = [pid_t](repeating: 0, count: Int(required) / MemoryLayout<pid_t>.size + 1024)
        let capacity = Int32(pids.count * MemoryLayout<pid_t>.size)
        let actual = proc_listpids(UInt32(PROC_UID_ONLY), geteuid(), &pids, capacity)
        guard actual > 0, actual < capacity else { throw Failure.unavailable }
        return Array(pids.prefix(Int(actual) / MemoryLayout<pid_t>.size))
    }
    private static func noPossibleLegacyProcess(_ matchesExecutable: (String) -> Bool) throws -> Bool {
        let bootstrap = Bundle.main.executableURL?.path
        for pid in try userProcesses() where pid > 1 && pid != getpid() {
            switch observe(pid) {
            case .absent: continue
            case .unknown: throw Failure.liveOrUnknown
            case .running(let identity):
                if matchesExecutable(identity.executable) || identity.executable == "/usr/bin/sandbox-exec" || identity.executable == bootstrap { return false }
            }
        }
        return true
    }
    private static func readRecord(_ directory: Int32) throws -> Record? {
        let fd = openat(directory, recordName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw Failure.unavailable }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_mode & 0o777 == 0o600, info.st_size > 0, info.st_size <= 16_384 else { throw Failure.changed }
        var bytes = [UInt8](repeating: 0, count: Int(info.st_size))
        guard read(fd, &bytes, bytes.count) == bytes.count else { throw Failure.unavailable }
        return try JSONDecoder().decode(Record.self, from: Data(bytes))
    }
    private static func openDirectory(_ root: URL) throws -> Int32 {
        guard root.isFileURL, root.host == nil || root.host == "", root.query == nil, root.fragment == nil,
              root.path.hasPrefix("/"), !root.path.contains("\0"), root.path.utf8.count < 4096 else { throw Failure.changed }
        var fd = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unavailable }
        do {
            for part in root.path.split(separator: "/") {
                guard part != ".", part != ".." else { throw Failure.changed }
                let next = openat(fd, String(part), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard next >= 0 else { throw Failure.unavailable }
                let old = fd; fd = next
                guard close(old) == 0 else { throw Failure.unavailable }
            }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else { throw Failure.changed }
            return fd
        } catch { close(fd); throw error }
    }
    private static func check(_ root: URL, identity: stat) throws {
        let fd = try openDirectory(root)
        defer { close(fd) }
        var current = stat()
        guard fstat(fd, &current) == 0, current.st_dev == identity.st_dev, current.st_ino == identity.st_ino,
              current.st_birthtimespec.tv_sec == identity.st_birthtimespec.tv_sec,
              current.st_birthtimespec.tv_nsec == identity.st_birthtimespec.tv_nsec else { throw Failure.changed }
    }
    private static func entries(_ fd: Int32) throws -> [String] {
        let copy = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard copy >= 0 else { throw Failure.unavailable }
        guard let stream = fdopendir(copy) else { close(copy); throw Failure.unavailable }
        defer { closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw Failure.unavailable }
                return names
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != ".", name != ".." { names.append(name) }
        }
    }
    private static func byteCount(_ fd: Int32) throws -> Int64 {
        var result: Int64 = 0
        for name in try entries(fd) {
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw Failure.unavailable }
            if info.st_mode & S_IFMT == S_IFDIR {
                let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { throw Failure.unavailable }
                defer { close(child) }
                result += try byteCount(child)
            } else { result += Int64(info.st_size) }
        }
        return result
    }
    private static func remove(_ root: URL, descriptor: Int32, identity: stat) throws {
        try check(root, identity: identity)
        try removeContents(descriptor)
        try check(root, identity: identity)
        guard rmdir(root.path) == 0 else { throw Failure.unavailable }
    }
    private static func removeContents(_ fd: Int32) throws {
        for name in try entries(fd) {
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw Failure.unavailable }
            if info.st_mode & S_IFMT == S_IFDIR {
                let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { throw Failure.unavailable }
                defer { close(child) }
                try removeContents(child)
                guard unlinkat(fd, name, AT_REMOVEDIR) == 0 else { throw Failure.unavailable }
            } else {
                guard unlinkat(fd, name, 0) == 0 else { throw Failure.unavailable }
            }
        }
    }
}
