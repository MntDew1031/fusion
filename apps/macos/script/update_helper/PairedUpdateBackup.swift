import Foundation
import CryptoKit
import Darwin

// Preservation copies and compares private bytes without interpreting or logging them.
// All traversal uses pinned, no-follow descriptors, including parent components.
private struct PairedFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

private enum PairedFS {
    static func check(_ value: Int32, _ operation: String) throws -> Int32 {
        guard value >= 0 else { throw PairedFailure("\(operation) failed (errno \(errno))") }
        return value
    }
    static func descriptor(_ path: String) throws -> Int32 {
        guard path.hasPrefix("/") else { throw PairedFailure("expected an absolute directory path") }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var fd = try check(open("/", flags), "open directory")
        do {
            for part in path.split(separator: "/") {
                guard part != ".." else { throw PairedFailure("untrusted directory path") }
                if part == "." { continue }
                let child = try check(openat(fd, String(part), flags), "open directory component")
                close(fd); fd = child
            }
            return fd
        } catch { close(fd); throw error }
    }
    static func statFD(_ fd: Int32) throws -> stat {
        var result = stat(); _ = try check(fstat(fd, &result), "stat descriptor"); return result
    }
    static func statAt(_ parent: Int32, _ leaf: String) throws -> stat {
        var result = stat(); _ = try check(fstatat(parent, leaf, &result, AT_SYMLINK_NOFOLLOW), "stat entry"); return result
    }
    static func statPath(_ path: String) throws -> stat {
        let fd = try descriptor(parent(path)); defer { close(fd) }
        return try statAt(fd, leaf(path))
    }
    static func exists(_ path: String) throws -> Bool {
        let fd = try descriptor(parent(path)); defer { close(fd) }
        var info = stat()
        if fstatat(fd, leaf(path), &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
        if errno == ENOENT { return false }
        throw PairedFailure("stat entry failed (errno \(errno))")
    }
    static func parent(_ path: String) -> String { (path as NSString).deletingLastPathComponent }
    static func leaf(_ path: String) -> String { (path as NSString).lastPathComponent }
    static func owned(_ info: stat, directory: Bool = false, privateMode: Bool = false) throws {
        guard info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG), info.st_uid == getuid() else {
            throw PairedFailure("expected an owned real directory or regular file")
        }
        if !directory && info.st_nlink != 1 { throw PairedFailure("unexpected hard link in preservation scope") }
        if privateMode && info.st_mode & 0o7777 != (directory ? 0o700 : 0o600) {
            throw PairedFailure("preservation scope must be private")
        }
    }
    static func stamp(_ info: stat) -> [Int64] {
        [Int64(info.st_dev), Int64(bitPattern: UInt64(info.st_ino)), Int64(info.st_mode), Int64(info.st_uid),
         Int64(info.st_gid), info.st_size, Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec),
         Int64(info.st_ctimespec.tv_sec), Int64(info.st_ctimespec.tv_nsec)]
    }
    static func identity(_ info: stat) -> [UInt64] { [UInt64(bitPattern: Int64(info.st_dev)), UInt64(info.st_ino)] }
    static func entries(_ fd: Int32) throws -> [String] {
        // A fresh open file description avoids sharing a directory offset with callers.
        let duplicate = try check(openat(fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC), "open directory listing")
        guard let directory = fdopendir(duplicate) else { close(duplicate); throw PairedFailure("open directory listing failed") }
        defer { closedir(directory) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 { throw PairedFailure("read directory failed (errno \(errno))") }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(validatingUTF8: $0) }
            }
            guard let name else { throw PairedFailure("unrepresentable preservation entry name") }
            if name != "." && name != ".." { names.append(name) }
        }
        return names.sorted()
    }
    static func read(_ fd: Int32, maximum: Int = 1024 * 1024) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: maximum)
        let count = Darwin.read(fd, &bytes, bytes.count)
        guard count >= 0 else { throw PairedFailure("read preservation entry failed (errno \(errno))") }
        return Data(bytes.prefix(count))
    }
    static func write(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                guard written > 0 else { throw PairedFailure("short backup write") }
                offset += written
            }
        }
    }
    static func mkdir(_ path: String) throws {
        let fd = try descriptor(parent(path)); defer { close(fd) }
        _ = try check(mkdirat(fd, leaf(path), 0o700), "create backup directory")
        _ = try check(fsync(fd), "sync backup parent")
    }
    static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: "\\A(?:" + pattern + ")\\z", options: .regularExpression) != nil
    }
}

enum PairedUpdateBackup {
    private static let support = "Library/Application Support/com.obsidian-raven.fusion.mac.dev"
    private static let productionPreferences = "Library/Preferences/com.obsidian-raven.fusion.mac.app.plist"
    private static let preferencesRetryMarker = "update-preferences-retry.txt"
    static let roots = ["chats", "chats-v2", "presentation", "projects", "source-saving", "local-worker/tasks", "local-worker/tasks-v2", "device-profile.json"]
    static let optional: Set<String> = ["chats", "chats-v2", "projects", "source-saving", "local-worker/tasks-v2"]
    static let citation = "local-citation(?:s|-status)-[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}"
    private static let workPattern = "fusion-update-[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"
    private static let validation = "scoped opaque copies and metadata inventory"

    // Rows retain Python's inventory semantics without reading private file contents.
    private struct Row: Equatable {
        var kind: mode_t
        var mode: mode_t
        var owner: uid_t
        var size: Int64?
        var seconds: Int64?
        var nanoseconds: Int64?
        var digest: String?
        var link: Data?
    }
    private static func inventory(_ path: String, bundle: Bool = false) throws -> [String: Row] {
        var result: [String: Row] = [:]
        func walk(_ parent: Int32, _ leaf: String, _ relative: String) throws {
            let before = try PairedFS.statAt(parent, leaf)
            var row = Row(kind: before.st_mode & S_IFMT, mode: before.st_mode & 0o7777, owner: before.st_uid)
            if bundle && before.st_mode & S_IFMT == S_IFLNK {
                var bytes = [UInt8](repeating: 0, count: Int(PATH_MAX) + 1)
                let count = readlinkat(parent, leaf, &bytes, bytes.count)
                guard count >= 0 && count < bytes.count else { throw PairedFailure("read application link failed") }
                row.link = Data(bytes.prefix(count))
            } else {
                let directory = before.st_mode & S_IFMT == S_IFDIR
                try PairedFS.owned(before, directory: directory)
                let fd = try PairedFS.check(openat(parent, leaf, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (directory ? O_DIRECTORY : 0)), "open preservation entry")
                defer { close(fd) }
                guard try PairedFS.stamp(PairedFS.statFD(fd)) == PairedFS.stamp(before) else { throw PairedFailure("preservation entry changed while opening") }
                if directory {
                    for child in try PairedFS.entries(fd) { try walk(fd, child, relative == "." ? child : relative + "/" + child) }
                } else {
                    row.size = before.st_size; row.seconds = Int64(before.st_mtimespec.tv_sec); row.nanoseconds = Int64(before.st_mtimespec.tv_nsec)
                    if bundle {
                        var digest = SHA256()
                        while true { let bytes = try PairedFS.read(fd); if bytes.isEmpty { break }; digest.update(data: bytes) }
                        row.digest = digest.finalize().map { String(format: "%02x", $0) }.joined()
                    }
                }
                guard try PairedFS.stamp(PairedFS.statFD(fd)) == PairedFS.stamp(before) else { throw PairedFailure("preservation entry changed during inventory") }
            }
            guard try PairedFS.stamp(PairedFS.statAt(parent, leaf)) == PairedFS.stamp(before) else { throw PairedFailure("preservation entry identity changed") }
            result[relative] = row
        }
        let parent = try PairedFS.descriptor(PairedFS.parent(path)); defer { close(parent) }
        try walk(parent, PairedFS.leaf(path), ".")
        return result
    }

    static func privateEntryCount(_ path: String, directory: Bool) throws -> Int {
        let entries = try inventory(path)
        guard entries["."]?.kind == (directory ? S_IFDIR : S_IFREG) else { throw PairedFailure("private backup root has the wrong type") }
        return entries.count
    }

    private static func copyPrivate(_ source: String, _ destination: String) throws -> Int {
        func copy(_ parent: Int32, _ name: String, _ target: Int32, _ leaf: String) throws {
            let before = try PairedFS.statAt(parent, name)
            let directory = before.st_mode & S_IFMT == S_IFDIR
            try PairedFS.owned(before, directory: directory)
            let fd = try PairedFS.check(openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (directory ? O_DIRECTORY : 0)), "open backup source")
            defer { close(fd) }
            guard try PairedFS.stamp(PairedFS.statFD(fd)) == PairedFS.stamp(before) else { throw PairedFailure("backup source changed while opening") }
            let output: Int32
            if directory {
                _ = try PairedFS.check(mkdirat(target, leaf, 0o700), "create backup directory")
                output = try PairedFS.check(openat(target, leaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC), "open backup directory")
            } else {
                output = try PairedFS.check(openat(target, leaf, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600), "create backup file")
            }
            do {
                defer { close(output) }
                if directory {
                    for child in try PairedFS.entries(fd) { try copy(fd, child, output, child) }
                } else {
                    while true { let bytes = try PairedFS.read(fd); if bytes.isEmpty { break }; try PairedFS.write(output, bytes) }
                }
                _ = try PairedFS.check(fchmod(output, before.st_mode & 0o7777), "preserve backup mode")
                var times = [before.st_atimespec, before.st_mtimespec]
                _ = try PairedFS.check(futimens(output, &times), "preserve backup timestamps")
                _ = try PairedFS.check(fsync(output), "sync backup entry")
            }
            guard try PairedFS.stamp(PairedFS.statFD(fd)) == PairedFS.stamp(before),
                  try PairedFS.stamp(PairedFS.statAt(parent, name)) == PairedFS.stamp(before) else { throw PairedFailure("backup source changed while copying") }
        }
        let expected = try inventory(source)
        let parent = try PairedFS.descriptor(PairedFS.parent(source)); defer { close(parent) }
        let target = try PairedFS.descriptor(PairedFS.parent(destination)); defer { close(target) }
        try copy(parent, PairedFS.leaf(source), target, PairedFS.leaf(destination))
        _ = try PairedFS.check(fsync(target), "sync backup parent")
        guard try inventory(source) == expected, try inventory(destination) == expected else { throw PairedFailure("opaque backup metadata differs") }
        guard try PairedFS.identity(PairedFS.statPath(source)) != PairedFS.identity(PairedFS.statPath(destination)) else { throw PairedFailure("backup aliases its source") }
        return expected.count
    }

    /// Compare the live and backup trees without interpreting private contents.
    static func verifyPrivateCopy(_ source: String, _ destination: String, directory: Bool, preference: Bool = false) throws -> Int {
        func compare(_ left: Int32, _ lhs: String, _ right: Int32, _ rhs: String, directory: Bool) throws -> Int {
            let sourceInfo = try PairedFS.statAt(left, lhs), backupInfo = try PairedFS.statAt(right, rhs)
            try PairedFS.owned(sourceInfo, directory: directory)
            try PairedFS.owned(backupInfo, directory: directory, privateMode: preference)
            let sourceStamp = PairedFS.stamp(sourceInfo), backupStamp = PairedFS.stamp(backupInfo)
            guard PairedFS.identity(sourceInfo) != PairedFS.identity(backupInfo),
                  preference || sourceInfo.st_mode == backupInfo.st_mode else { throw PairedFailure("private copy metadata differs") }
            let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (directory ? O_DIRECTORY : 0)
            let sourceFD = try PairedFS.check(openat(left, lhs, flags), "open live preservation entry")
            defer { close(sourceFD) }
            let backupFD = try PairedFS.check(openat(right, rhs, flags), "open copied preservation entry")
            defer { close(backupFD) }
            guard try PairedFS.stamp(PairedFS.statFD(sourceFD)) == sourceStamp,
                  try PairedFS.stamp(PairedFS.statFD(backupFD)) == backupStamp else { throw PairedFailure("private copy changed while opening") }

            var count = 1
            if directory {
                let names = try PairedFS.entries(sourceFD)
                guard try names == PairedFS.entries(backupFD) else { throw PairedFailure("private copy entries differ") }
                for name in names {
                    let info = try PairedFS.statAt(sourceFD, name)
                    count += try compare(sourceFD, name, backupFD, name, directory: info.st_mode & S_IFMT == S_IFDIR)
                }
            } else {
                guard sourceInfo.st_size == backupInfo.st_size,
                      sourceInfo.st_mtimespec.tv_sec == backupInfo.st_mtimespec.tv_sec,
                      sourceInfo.st_mtimespec.tv_nsec == backupInfo.st_mtimespec.tv_nsec else { throw PairedFailure("private copy metadata differs") }
                while true {
                    let bytes = try PairedFS.read(sourceFD)
                    guard try bytes == PairedFS.read(backupFD) else { throw PairedFailure("private copy bytes differ") }
                    if bytes.isEmpty { break }
                }
            }
            guard try PairedFS.stamp(PairedFS.statFD(sourceFD)) == sourceStamp,
                  try PairedFS.stamp(PairedFS.statFD(backupFD)) == backupStamp,
                  try PairedFS.stamp(PairedFS.statAt(left, lhs)) == sourceStamp,
                  try PairedFS.stamp(PairedFS.statAt(right, rhs)) == backupStamp else { throw PairedFailure("private copy changed during comparison") }
            return count
        }
        let left = try PairedFS.descriptor(PairedFS.parent(source)); defer { close(left) }
        let right = try PairedFS.descriptor(PairedFS.parent(destination)); defer { close(right) }
        return try compare(left, PairedFS.leaf(source), right, PairedFS.leaf(destination), directory: directory)
    }

    private static func command(_ arguments: [String], timeout: TimeInterval = 120) throws -> Data {
        let process = Process(); process.executableURL = URL(fileURLWithPath: arguments[0]); process.arguments = Array(arguments.dropFirst())
        let pipe = Pipe(); process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
        let outputFD = pipe.fileHandleForReading.fileDescriptor
        let flags = try PairedFS.check(fcntl(outputFD, F_GETFL), "get command output flags")
        _ = try PairedFS.check(fcntl(outputFD, F_SETFL, flags | O_NONBLOCK), "set command output flags")
        defer { try? pipe.fileHandleForReading.close() }
        try process.run()
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeout * 1_000_000_000)
        // Nonblocking drainage gives both child execution and pipe EOF the same
        // deadline. An inherited pipe held by a descendant cannot strand locks.
        var output = Data(), bytes = [UInt8](repeating: 0, count: 65536), eof = false
        do {
            while true {
                if !eof {
                    let count = Darwin.read(outputFD, &bytes, bytes.count)
                    if count > 0 { output.append(contentsOf: bytes.prefix(count)) }
                    else if count == 0 { eof = true }
                    else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                        throw PairedFailure("read command output failed (errno \(errno))")
                    }
                }
                if eof && !process.isRunning { break }
                if DispatchTime.now().uptimeNanoseconds >= deadline { throw PairedFailure("\(PairedFS.leaf(arguments[0])) timed out") }
                if eof { _ = poll(nil, 0, 20) }
                else {
                    var ready = pollfd(fd: outputFD, events: Int16(POLLIN | POLLHUP), revents: 0)
                    _ = poll(&ready, 1, 20)
                }
            }
        } catch {
            if process.isRunning {
                // Match subprocess.run(timeout=...): stop only this owned child,
                // not a process group or any unrelated process. Never wait forever.
                _ = Darwin.kill(process.processIdentifier, SIGKILL)
                let reapDeadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
                while process.isRunning && DispatchTime.now().uptimeNanoseconds < reapDeadline { _ = poll(nil, 0, 10) }
            }
            throw error
        }
        guard process.terminationStatus == 0 else { throw PairedFailure("\(PairedFS.leaf(arguments[0])) failed (\(process.terminationStatus))") }
        return output
    }
    private static func stopped(_ installed: String) throws {
        #if FUSION_UPDATER_FIXTURES
        if installed.hasSuffix("/Applications/Fusion.app") {
            let root = String(installed.dropLast("/Applications/Fusion.app".count))
            try fixtureRoot(root)
            let probe = Process()
            probe.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
            probe.arguments = ["-U", String(getuid()), "-x", "-f", installed + "/Contents/MacOS/FusionMac"]
            probe.standardOutput = Pipe(); probe.standardError = Pipe()
            try probe.run(); probe.waitUntilExit()
            if probe.terminationStatus == 0 { throw PairedFailure("Fusion is still running") }
            guard probe.terminationReason == .exit, probe.terminationStatus == 1 else { throw PairedFailure("cannot inspect synthetic fixture process") }
            return
        }
        #endif
        let output = try command(["/bin/ps", "-axo", "comm="])
        guard let commands = String(data: output, encoding: .utf8) else { throw PairedFailure("invalid process inventory") }
        if commands.components(separatedBy: .newlines).contains(installed + "/Contents/MacOS/FusionMac") { throw PairedFailure("Fusion is still running") }
    }
    private struct Scope { var roots: [(String, String)]; var absent: [String]; var locks: [String] }
    private static func scope(_ home: String) throws -> Scope {
        let base = home + "/" + support
        let directory = try PairedFS.descriptor(base); defer { close(directory) }
        try PairedFS.owned(PairedFS.statFD(directory), directory: true, privateMode: true)
        let citations = try PairedFS.entries(directory).filter { PairedFS.matches($0, citation) }
        let allRoots = roots + citations
        var absent: [String] = []
        for name in roots where optional.contains(name) { if try !PairedFS.exists(base + "/" + name) { absent.append(name) } }
        var locks = [base + "/.profile.lock", base + "/presentation/.workspace-presentation.lock"]
        var active = false
        for (name, names) in [("chats", [".chat-session.lock", ".chats.lock"]), ("chats-v2", [".session.lock", ".lock"])] where !absent.contains(name) {
            let fd = try PairedFS.descriptor(base + "/" + name); defer { close(fd) }
            try PairedFS.owned(PairedFS.statFD(fd), directory: true, privateMode: true)
            active = true
            locks += names.map { base + "/" + name + "/" + $0 }
        }
        guard active else { throw PairedFailure("no active chat root exists") }
        for name in citations {
            let fd = try PairedFS.descriptor(base + "/" + name); defer { close(fd) }
            try PairedFS.owned(PairedFS.statFD(fd), directory: true, privateMode: true)
            locks.append(base + "/" + name + "/.writer.lock")
        }
        return Scope(roots: allRoots.map { ($0, base + "/" + $0) }, absent: absent.sorted(), locks: locks)
    }
    private static func locks(_ paths: [String]) throws -> [Int32] {
        var held: [Int32] = []
        do {
            for path in paths {
                let parent = try PairedFS.descriptor(PairedFS.parent(path)); defer { close(parent) }
                let fd = try PairedFS.check(openat(parent, PairedFS.leaf(path), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC), "open profile lock"); defer { close(fd) }
                try PairedFS.owned(PairedFS.statFD(fd), privateMode: true)
                _ = try PairedFS.check(flock(fd, LOCK_EX | LOCK_NB), "acquire profile lock")
                guard try PairedFS.stamp(PairedFS.statFD(fd)) == PairedFS.stamp(PairedFS.statAt(parent, PairedFS.leaf(path))) else { throw PairedFailure("profile lock changed during acquisition") }
                let inherited = try PairedFS.check(fcntl(fd, F_DUPFD, 20), "duplicate profile lock")
                guard inherited < 200 else { close(inherited); throw PairedFailure("too many profile locks") }
                held.append(inherited)
            }
            return held
        } catch { held.forEach { close($0) }; throw error }
    }
    private static func timestamp() -> String {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0); formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return formatter.string(from: Date())
    }
    private static func verifiedReceipt(_ backup: String) throws {
        let directory = try PairedFS.descriptor(backup); defer { close(directory) }
        let fd = try PairedFS.check(openat(directory, "VERIFIED.json", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK), "open paired backup receipt"); defer { close(fd) }
        try PairedFS.owned(PairedFS.statFD(fd))
        var data = Data()
        while data.count <= 1024 * 1024 {
            let chunk = try PairedFS.read(fd, maximum: min(65536, 1024 * 1024 + 1 - data.count))
            if chunk.isEmpty { break }; data.append(chunk)
        }
        guard data.count <= 1024 * 1024 else { throw PairedFailure("oversized paired backup receipt") }
        guard let receipt = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw PairedFailure("newest earlier paired backup receipt is malformed") }
        guard receipt["status"] as? String == "verified", receipt["backup"] as? String == backup else { throw PairedFailure("newest earlier paired backup has no matching verified receipt") }
        guard receipt["privateValidation"] as? String == validation else { throw PairedFailure("newest earlier paired backup validation is unknown") }
        try PairedFS.owned(PairedFS.statPath(backup + "/Fusion.app"), directory: true)
        try PairedFS.owned(PairedFS.statPath(backup + "/preferences"), directory: true)
        func boolean(_ key: String, _ expected: Bool) -> Bool {
            guard let number = receipt[key] as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
            return number.boolValue == expected
        }
        let typed = boolean("allowlistedPreferenceSnapshot", true)
        let opaque = boolean("opaquePreferenceBackup", true) && boolean("preferenceValuesParsed", false)
        guard typed != opaque else { throw PairedFailure("newest earlier paired backup has no unambiguous preference snapshot") }
        try PairedFS.owned(PairedFS.statPath(backup + "/preferences/" + (typed ? "nonsecret.plist" : "production-preferences.plist")))
    }
    private struct RestartPreferencesPending: Error, CustomStringConvertible {
        let description = "Restart preferences did not settle on disk. Try again."
    }

    private static func restartPreferencesStamp(_ path: String, attempt: String) throws -> [Int64]? {
        let parent = try PairedFS.descriptor(PairedFS.parent(path)); defer { close(parent) }
        let leaf = PairedFS.leaf(path)
        let fd = try PairedFS.check(openat(parent, leaf, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK), "open restart preferences")
        defer { close(fd) }
        let info = try PairedFS.statFD(fd)
        try PairedFS.owned(info)
        guard info.st_size > 0, info.st_size <= 16 * 1024 * 1024 else { return nil }
        var data = Data()
        while data.count < Int(info.st_size) {
            let bytes = try PairedFS.read(fd, maximum: min(64 * 1024, Int(info.st_size) - data.count))
            guard !bytes.isEmpty else { return nil }
            data.append(bytes)
        }
        let stamp = PairedFS.stamp(info)
        guard try PairedFS.stamp(PairedFS.statFD(fd)) == stamp,
              try PairedFS.stamp(PairedFS.statAt(parent, leaf)) == stamp,
              let values = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let target = values["fusion.native.updates.restartTarget"] as? [String: Any],
              target["attempt"] as? String == attempt else { return nil }
        return stamp
    }

    private static func waitForRestartPreferences(_ path: String, attempt: String) throws -> [Int64] {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        var matching: (stamp: [Int64], since: TimeInterval)?
        while ProcessInfo.processInfo.systemUptime < deadline {
            let stamp = try? restartPreferencesStamp(path, attempt: attempt)
            let now = ProcessInfo.processInfo.systemUptime
            guard now < deadline else { break }
            if let stamp {
                if let previous = matching, previous.stamp == stamp {
                    if now - previous.since >= 0.5 { return stamp }
                } else {
                    matching = (stamp, now)
                }
            } else {
                matching = nil
            }
            Thread.sleep(forTimeInterval: min(0.1, deadline - now))
        }
        throw RestartPreferencesPending()
    }

    private static func backup(_ home: String, _ installed: String, _ build: String, _ scope: Scope,
                               _ lockCount: Int, expectedPreferences: [Int64]? = nil) throws -> String {
        let livePreferences = home + "/" + productionPreferences
        func requireExpectedPreferences() throws {
            if let expectedPreferences,
               (try? PairedFS.stamp(PairedFS.statPath(livePreferences))) != expectedPreferences {
                throw RestartPreferencesPending()
            }
        }
        try requireExpectedPreferences()
        let backupName = "Fusion-Recovery-Backups.noindex", backups = home + "/" + backupName
        let homeFD = try PairedFS.descriptor(home); defer { close(homeFD) }
        try PairedFS.owned(PairedFS.statFD(homeFD), directory: true)
        if mkdirat(homeFD, backupName, 0o700) == 0 {
            _ = try PairedFS.check(fsync(homeFD), "sync backup root parent")
        } else if errno != EEXIST {
            throw PairedFailure("create backup root failed (errno \(errno))")
        }
        let directory = try PairedFS.check(openat(homeFD, backupName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC), "open backup root")
        defer { close(directory) }
        try PairedFS.owned(PairedFS.statFD(directory), directory: true, privateMode: true)
        let name = "scoped-preinstall-" + build + "-" + timestamp()
        _ = try PairedFS.check(mkdirat(directory, name, 0o700), "create paired backup")
        _ = try PairedFS.check(fsync(directory), "sync paired backup")
        let backup = backups + "/" + name
        try PairedFS.mkdir(backup + "/preferences")
        let preference = backup + "/preferences/production-preferences.plist"
        try requireExpectedPreferences()
        _ = try copyPrivate(livePreferences, preference)
        try requireExpectedPreferences()
        let prefParent = try PairedFS.descriptor(PairedFS.parent(preference)); defer { close(prefParent) }
        let pref = try PairedFS.check(openat(prefParent, PairedFS.leaf(preference), O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK), "open preference backup"); defer { close(pref) }
        try PairedFS.owned(PairedFS.statFD(pref))
        _ = try PairedFS.check(fchmod(pref, 0o600), "make preference backup private")
        let expected = try inventory(installed, bundle: true)
        _ = try command(["/usr/bin/ditto", installed, backup + "/Fusion.app"])
        guard try inventory(installed, bundle: true) == expected, try inventory(backup + "/Fusion.app", bundle: true) == expected else { throw PairedFailure("application backup differs") }
        _ = try command(["/usr/bin/codesign", "--verify", "--deep", "--strict", backup + "/Fusion.app"])
        let active = home + "/" + support + "/chats-v2"
        let activeIdentity = try scope.absent.contains("chats-v2") ? nil : PairedFS.identity(PairedFS.statPath(active))
        var count = 0
        for (name, source) in scope.roots where !scope.absent.contains(name) {
            let destination = backup + "/" + name
            let parent = PairedFS.parent(destination)
            if parent != backup { if try !PairedFS.exists(parent) { try PairedFS.mkdir(parent) } }
            count += try copyPrivate(source, destination)
        }
        for (name, source) in scope.roots where scope.absent.contains(name) {
            if try PairedFS.exists(source) { throw PairedFailure("an absent private root appeared") }
        }
        if let activeIdentity, try PairedFS.identity(PairedFS.statPath(active)) != activeIdentity { throw PairedFailure("active chat root changed") }
        var receipt: [String: Any] = ["status": "verified", "backup": backup, "privateRootCount": scope.roots.count - scope.absent.count,
            "privateEntryCount": count, "privateRootsAbsent": scope.absent, "privateValidation": validation, "locksHeld": lockCount,
            "excludedProtectedRoots": ["subscriptions", "account metadata"], "separateGuardBaseline": "earlier full paired backup when present",
            "opaquePreferenceBackup": true, "preferenceValuesParsed": false]
        if let activeIdentity { receipt["chatV2SourceInode"] = activeIdentity[1] }
        var data = try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys]); data.append(0x0a)
        let pair = try PairedFS.descriptor(backup); defer { close(pair) }
        let output = try PairedFS.check(openat(pair, "VERIFIED.json", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600), "create verified receipt"); defer { close(output) }
        try PairedFS.write(output, data); _ = try PairedFS.check(fsync(output), "sync verified receipt")
        try verifiedReceipt(backup)
        return backup
    }
    private static func compare(_ left: String, _ right: String) throws {
        _ = try inventory(left); _ = try inventory(right)
        guard try inventory(left, bundle: true) == inventory(right, bundle: true) else { throw PairedFailure("pinned updater resources changed") }
    }
    private static func realHome() throws -> String {
        guard let user = getpwuid(getuid()), let path = user.pointee.pw_dir else { throw PairedFailure("could not locate current user's home") }
        return String(cString: path)
    }
    private static func trash(_ work: String, _ home: String, temporary: String? = nil) throws {
        let root: String
        if let temporary { root = temporary } else {
            let data = try command(["/usr/bin/getconf", "DARWIN_USER_TEMP_DIR"])
            guard let text = String(data: data, encoding: .utf8) else { throw PairedFailure("invalid temporary root") }
            let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let resolved = realpath(path, nil) else { throw PairedFailure("could not resolve temporary root") }
            defer { free(resolved) }; root = String(cString: resolved)
        }
        guard PairedFS.parent(work) == root, PairedFS.matches(PairedFS.leaf(work), workPattern) else { throw PairedFailure("refusing to trash an unrecognized updater staging path") }
        let parent = try PairedFS.descriptor(root); defer { close(parent) }
        let destination = try PairedFS.descriptor(home + "/.Trash"); defer { close(destination) }
        try PairedFS.owned(PairedFS.statAt(parent, PairedFS.leaf(work)), directory: true, privateMode: true)
        try PairedFS.owned(PairedFS.statFD(destination), directory: true)
        let target = PairedFS.leaf(work) + "-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        _ = try PairedFS.check(renameatx_np(parent, PairedFS.leaf(work), destination, target, UInt32(RENAME_EXCL)), "could not move updater staging to Trash")
        _ = try PairedFS.check(fsync(destination), "sync Trash"); _ = try PairedFS.check(fsync(parent), "sync staging parent")
    }
    private static func temporaryRoot() throws -> String {
        let data = try command(["/usr/bin/getconf", "DARWIN_USER_TEMP_DIR"])
        guard let text = String(data: data, encoding: .utf8),
              let resolved = realpath(text.trimmingCharacters(in: .whitespacesAndNewlines), nil)
        else { throw PairedFailure("could not resolve temporary root") }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func requireUnmounted(_ work: String) throws {
        var mounts: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&mounts, MNT_NOWAIT)
        guard count > 0, let mounts else { throw PairedFailure("could not inspect mounted filesystems") }
        for index in 0..<Int(count) {
            let point = withUnsafePointer(to: &mounts[index].f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            guard point != work && !point.hasPrefix(work + "/") else {
                throw PairedFailure("updater staging is still mounted")
            }
        }
    }

    private static func validateWork(_ work: String, _ root: String) throws -> GuardIdentity {
        guard PairedFS.parent(work) == root, PairedFS.matches(PairedFS.leaf(work), workPattern) else {
            throw PairedFailure("refusing to remove an unrecognized updater staging path")
        }
        let directory = try PairedFS.descriptor(work); defer { close(directory) }
        let info = try PairedFS.statFD(directory)
        try PairedFS.owned(info, directory: true, privateMode: true)
        try requireUnmounted(work)
        let names = Set(try PairedFS.entries(directory))
        guard names.isSubset(of: ["update.dmg", "Fusion.app", "Updater", "mount"]) else {
            throw PairedFailure("updater staging contains unrecognized entries")
        }
        if names.contains("mount") {
            let mount = try PairedFS.descriptor(work + "/mount"); defer { close(mount) }
            try PairedFS.owned(PairedFS.statFD(mount), directory: true)
            guard try PairedFS.statFD(mount).st_dev == info.st_dev, try PairedFS.entries(mount).isEmpty else {
                throw PairedFailure("updater mount directory is not empty")
            }
        }
        // Validate the complete tree before deleting anything. Bundle symlinks
        // are unlinked by removeTree; they are never traversed.
        func validateTree(_ fd: Int32) throws {
            for name in try GuardFS.names(fd) {
                let child = try GuardFS.statAt(fd, name)
                guard child.st_uid == getuid(), child.st_dev == info.st_dev else {
                    throw PairedFailure("updater entry ownership or volume changed")
                }
                if GuardFS.dir(child) {
                    let next = try PairedFS.check(openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC), "open updater entry")
                    defer { close(next) }
                    guard try GuardFS.id(GuardFS.statFD(next)) == GuardFS.id(child) else {
                        throw PairedFailure("updater entry identity changed")
                    }
                    try validateTree(next)
                } else if !(GuardFS.file(child) && child.st_nlink == 1) && !GuardFS.link(child) {
                    throw PairedFailure("unexpected updater entry type")
                }
            }
        }
        try validateTree(directory)
        return GuardFS.id(info)
    }

    private static func discardWork(_ work: String, temporary: String? = nil,
                                    expected: GuardIdentity? = nil, entries: [String: [UInt64]]) throws {
        let root = try temporary ?? temporaryRoot()
        let identity = try validateWork(work, root)
        guard expected == nil || expected == identity else { throw PairedFailure("completed staging identity changed") }
        try GuardFS.directory(root) {
            try InstallerRetention.removeTree($0, PairedFS.leaf(work), identity, validateEntry: { relative, info in
                guard entries[relative] == PairedFS.identity(info) + [UInt64(info.st_mode & S_IFMT)] else {
                    throw PairedFailure("completed staging entry changed during removal")
                }
            })
        }
    }

    private static let completionReceiptLimit = 8 * 1024 * 1024

    private static func workEntries(_ work: String) throws -> [String: [UInt64]] {
        try GuardFS.directory(work) { fd in
            var entries: [String: [UInt64]] = [:]
            func walk(_ parent: Int32, _ prefix: String, _ depth: Int) throws {
                guard depth <= 64 else { throw PairedFailure("updater staging is too deeply nested") }
                for name in try GuardFS.names(parent) {
                    let relative = prefix + name
                    guard entries.count < 50_000, relative.utf8.count <= 4096 else {
                        throw PairedFailure("updater staging manifest is too large")
                    }
                    let info = try GuardFS.statAt(parent, name)
                    entries[relative] = PairedFS.identity(info) + [UInt64(info.st_mode & S_IFMT)]
                    if GuardFS.dir(info) {
                        let child = try PairedFS.check(openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC), "open staging manifest entry")
                        defer { close(child) }
                        guard try GuardFS.id(GuardFS.statFD(child)) == GuardFS.id(info) else {
                            throw PairedFailure("updater manifest entry identity changed")
                        }
                        try walk(child, relative + "/", depth + 1)
                    }
                }
            }
            try walk(fd, "", 0)
            return entries
        }
    }

    private static func readInstalledRelease(_ installed: String) throws -> (version: String, build: String) {
        let path = installed + "/Contents/Info.plist"
        let parent = try PairedFS.descriptor(PairedFS.parent(path)); defer { close(parent) }
        let fd = try PairedFS.check(openat(parent, "Info.plist", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC), "open installed release")
        defer { close(fd) }
        try PairedFS.owned(PairedFS.statFD(fd))
        guard let values = try PropertyListSerialization.propertyList(from: GuardFS.read(fd, limit: 65536), options: [], format: nil) as? [String: Any],
              let version = values["CFBundleShortVersionString"] as? String,
              let build = values["CFBundleVersion"] as? String else { throw PairedFailure("invalid installed release") }
        try releaseIdentity(version, build)
        return (version, build)
    }

    private static func installedRelease(_ installed: String, _ version: String, _ build: String) throws {
        try releaseIdentity(version, build)
        let current = try readInstalledRelease(installed)
        guard current.version == version, current.build == build else {
            throw PairedFailure("completed update release differs from installed app")
        }
    }

    private static func completeWork(_ work: String, _ version: String, _ build: String,
                                     home: String, installed: String, temporary: String) throws {
        try installedRelease(installed, version, build)
        let identity = try validateWork(work, temporary)
        let installedIdentity = try PairedFS.identity(PairedFS.statPath(installed))
        let profile = try PairedFS.descriptor(home + "/" + support); defer { close(profile) }
        try PairedFS.owned(PairedFS.statFD(profile), directory: true, privateMode: true)
        let name = "update-completed-" + String(PairedFS.leaf(work).dropFirst("fusion-update-".count)) + ".json"
        let temporaryName = name + ".tmp"
        let receipt: [String: Any] = ["work": work, "workDevice": Int64(identity.device),
            "workInode": UInt64(identity.inode), "installedIdentity": installedIdentity,
            "version": version, "build": build, "entries": try workEntries(work)]
        let fd = try PairedFS.check(openat(profile, temporaryName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600), "create completed update receipt")
        defer { close(fd); _ = unlinkat(profile, temporaryName, 0) }
        let data = try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys])
        guard data.count <= completionReceiptLimit else { throw PairedFailure("completed staging receipt is too large") }
        try PairedFS.write(fd, data)
        _ = try PairedFS.check(fsync(fd), "sync completed update receipt")
        _ = try PairedFS.check(renameatx_np(profile, temporaryName, profile, name, UInt32(RENAME_EXCL)), "publish completed update receipt")
        _ = try PairedFS.check(fsync(profile), "sync completed update directory")
    }

    #if FUSION_UPDATER_FIXTURES
    private static var fixtureBeforeCompletedRemoval: ((String) throws -> Void)?
    #endif

    private static func cleanCompleted(home: String, installed: String, temporary: String,
                                       verifyInstalled: () throws -> Void = {}, afterWork: () -> Void = {}) throws {
        let profile = try PairedFS.descriptor(home + "/" + support); defer { close(profile) }
        try PairedFS.owned(PairedFS.statFD(profile), directory: true, privateMode: true)
        guard try !PairedFS.exists(PairedFS.parent(installed) + "/.fusion-install.lock") else {
            throw PairedFailure("installer is active or requires recovery")
        }
        let names = try PairedFS.entries(profile).filter {
            PairedFS.matches($0, "update-completed-[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\\.json")
        }
        guard !names.isEmpty else { return }
        let authenticatedIdentity = try PairedFS.identity(PairedFS.statPath(installed))
        try verifyInstalled()
        guard try PairedFS.identity(PairedFS.statPath(installed)) == authenticatedIdentity else {
            throw PairedFailure("installed app changed during cleanup verification")
        }
        var refused = false
        for name in names {
            do {
                let fd = try PairedFS.check(openat(profile, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC), "open completed update receipt")
                defer { close(fd) }
                let info = try PairedFS.statFD(fd)
                try PairedFS.owned(info, privateMode: true)
                guard info.st_size > 0, info.st_size <= completionReceiptLimit else {
                    throw PairedFailure("invalid completed update receipt size")
                }
                guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw PairedFailure("completed update cleanup is active") }
                guard let receipt = try JSONSerialization.jsonObject(with: GuardFS.read(fd, limit: completionReceiptLimit)) as? [String: Any],
                      let work = receipt["work"] as? String, let version = receipt["version"] as? String,
                      let build = receipt["build"] as? String,
                      let device = GuardFS.integer(receipt["workDevice"]), let inode = GuardFS.integer(receipt["workInode"]),
                      device >= Int64(Int32.min), device <= Int64(Int32.max), inode > 0,
                      let installedIdentity = receipt["installedIdentity"] as? [UInt64],
                      let expectedEntries = receipt["entries"] as? [String: [UInt64]],
                      name == "update-completed-" + String(PairedFS.leaf(work).dropFirst("fusion-update-".count)) + ".json",
                      PairedFS.parent(work) == temporary, PairedFS.matches(PairedFS.leaf(work), workPattern)
                else { throw PairedFailure("invalid completed update receipt") }
                try releaseIdentity(version, build)
                let current = try readInstalledRelease(installed)
                let currentIdentity = try PairedFS.identity(PairedFS.statPath(installed))
                // A later authenticated build can retire an older completed
                // download. Rollbacks and same-release replacement bundles
                // cannot authorize this receipt.
                guard currentIdentity == authenticatedIdentity,
                      let completedBuild = Int(build), let currentBuild = Int(current.build),
                      currentBuild > completedBuild ||
                        (currentBuild == completedBuild && current.version == version &&
                         currentIdentity == installedIdentity) else {
                    throw PairedFailure("completed update installation identity changed")
                }
                if try PairedFS.exists(work) {
                    let entries = try workEntries(work)
                    guard entries.allSatisfy({ expectedEntries[$0.key] == $0.value }) else {
                        throw PairedFailure("completed staging entry identity changed")
                    }
                    #if FUSION_UPDATER_FIXTURES
                    try fixtureBeforeCompletedRemoval?(work)
                    #endif
                    try discardWork(work, temporary: temporary,
                                    expected: GuardIdentity(device: dev_t(device), inode: ino_t(inode)), entries: expectedEntries)
                }
                afterWork()
                guard try PairedFS.identity(PairedFS.statAt(profile, name)) == PairedFS.identity(info) else {
                    throw PairedFailure("completed update receipt identity changed")
                }
                _ = try PairedFS.check(unlinkat(profile, name, 0), "retire completed update receipt")
                _ = try PairedFS.check(fsync(profile), "sync completed update directory")
            } catch {
                refused = true
                fputs("Completed updater staging retained: \(error).\n", stderr)
            }
        }
        if refused { throw PairedFailure("some completed update staging requires inspection") }
    }
    private static func releaseIdentity(_ version: String, _ build: String) throws {
        guard PairedFS.matches(build, "[1-9][0-9]{0,8}"), PairedFS.matches(version, "[0-9]+\\.[0-9]+\\.[0-9]+") else { throw PairedFailure("invalid release identity") }
    }
    private static func execute(_ arguments: [String], environment: [String: String]) throws -> Never {
        let argv = arguments.map { strdup($0)! } + [nil]
        let envp = environment.sorted { $0.key < $1.key }.map { strdup($0.key + "=" + $0.value)! } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        execve(arguments[0], argv, envp)
        throw PairedFailure("exec publisher failed (errno \(errno))")
    }
    // Result files contain only this closed vocabulary. Diagnostics stay in logs.
    private static let preferencesPendingReason = "preferencesPending"
    private static let resultCodes: Set<String> = ["permission", "location", "quarantine", "signature", "staged", "running", "profile", preferencesPendingReason, "replacement", "relaunch", "unknown"]
    // access checks the caller's effective filesystem authorization, including
    // ACL rights needed to add a staged directory and replace the current app.
    // Status 77 is reserved for an OS permission denial; other guard failures
    // must not be mislabeled as permissions by the shell cleanup path.
    private static func installPermission(_ installed: String) throws -> Int32 {
        let parent = PairedFS.parent(installed)
        let parentFD = try PairedFS.descriptor(parent); defer { close(parentFD) }
        let appFD = try PairedFS.descriptor(installed); defer { close(appFD) }
        let uid = getuid(), parentOwner = try PairedFS.statFD(parentFD).st_uid
        guard try PairedFS.statFD(appFD).st_uid == uid, parentOwner == 0 || parentOwner == uid else { return 77 }
        for (path, rights) in [(parent, _APPEND_OK | _RMFILE_OK), (installed, _DELETE_OK)] {
            if access(path, W_OK | X_OK) != 0 || access(path, rights) != 0 {
                if errno == EACCES || errno == EPERM || errno == EROFS { return 77 }
                throw PairedFailure("could not check update installation permissions")
            }
        }
        return 0
    }
    private static func validAttempt(_ attempt: String) -> Bool {
        UUID(uuidString: attempt)?.uuidString.lowercased() == attempt
    }
    private static func writeResult(_ home: String, _ attempt: String, _ reason: String) throws {
        guard validAttempt(attempt), resultCodes.contains(reason) else { throw PairedFailure("invalid updater result identity or reason") }
        let profile = try PairedFS.descriptor(home + "/" + support)
        defer { close(profile) }
        try PairedFS.owned(PairedFS.statFD(profile), directory: true, privateMode: true)
        // Exclusive creation refuses existing files, symlinks and hard links. A
        // later cleanup must not overwrite the original failure for this attempt.
        let name = "update-result-" + attempt + ".txt"
        let output = try PairedFS.check(openat(profile, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600), "create update result")
        defer { close(output) }
        try PairedFS.owned(PairedFS.statFD(output), privateMode: true)
        try PairedFS.write(output, Data((reason + "\n").utf8))
        _ = try PairedFS.check(fsync(output), "sync update result")
        _ = try PairedFS.check(fsync(profile), "sync update result directory")
    }

    /// A failed write can leave no restart target for the relaunched app to consume.
    private static func writePreferencesRetry(_ home: String, _ attempt: String) throws {
        let profile = try PairedFS.descriptor(home + "/" + support); defer { close(profile) }
        try PairedFS.owned(PairedFS.statFD(profile), directory: true, privateMode: true)
        let temporary = "update-preferences-retry-" + attempt + ".tmp"
        let fd = try PairedFS.check(openat(profile, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600), "create update retry notice")
        defer { close(fd); _ = unlinkat(profile, temporary, 0) }
        try PairedFS.write(fd, Data((attempt + "\n").utf8))
        _ = try PairedFS.check(fsync(fd), "sync update retry notice")
        _ = try PairedFS.check(renameat(profile, temporary, profile, preferencesRetryMarker), "publish update retry notice")
        _ = try PairedFS.check(fsync(profile), "sync update retry directory")
    }
    private struct ApplyFailure: Error, CustomStringConvertible {
        let reason: String
        let underlying: Error
        var description: String { String(describing: underlying) }
    }
    private static func apply(_ work: String, _ version: String, _ build: String, _ attempt: String) throws {
        var phase = "profile"
        do {
            guard validAttempt(attempt) else { throw PairedFailure("invalid updater attempt identity") }
            let home = try realHome(), installed = "/Applications/Fusion.app"
            phase = "permission"
            try PairedFS.owned(PairedFS.statPath(installed), directory: true)
            phase = "location"
            let priorIdentity = try PairedFS.identity(PairedFS.statPath(installed))
            let trusted = installed + "/Contents/Resources/Updater"
            let trustedResources = try PairedFS.descriptor(trusted)
            defer { close(trustedResources) }
            phase = "staged"
            try releaseIdentity(version, build)
            let directory = try PairedFS.descriptor(work); defer { close(directory) }
            try PairedFS.owned(PairedFS.statFD(directory), directory: true, privateMode: true)
            try compare(trusted, work + "/Updater")
            phase = "profile"
            let profile = try PairedFS.descriptor(home + "/" + support); defer { close(profile) }
            try PairedFS.owned(PairedFS.statFD(profile), directory: true, privateMode: true)
            let logs = try PairedFS.descriptor(home + "/" + support + "/logs"); defer { close(logs) }
            try PairedFS.owned(PairedFS.statFD(logs), directory: true)
            let logName = "update-" + timestamp() + "-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() + ".log"
            let log = try PairedFS.check(openat(logs, logName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600), "create updater log")
            defer { close(log) }
            _ = try PairedFS.check(dup2(log, STDOUT_FILENO), "redirect updater output")
            _ = try PairedFS.check(dup2(log, STDERR_FILENO), "redirect updater errors")
            phase = "running"
            try stopped(installed)
            phase = "profile"
            let scope = try scope(home), held = try locks(scope.locks)
            defer { held.forEach { close($0) } }
            phase = "running"
            try stopped(installed)
            phase = "profile"
            let settled = try waitForRestartPreferences(home + "/" + productionPreferences, attempt: attempt)
            let backup = try backup(home, installed, build, scope, held.count, expectedPreferences: settled)
            phase = "running"
            try stopped(installed)
            // The backup can outlive another install attempt. Check the original
            // bundle and its resources again before opening its publisher script.
            phase = "signature"
            try verifyInstalledDeveloperID(installed)
            phase = "staged"
            try compare(trusted, work + "/Updater")
            guard try PairedFS.identity(PairedFS.statPath(installed)) == priorIdentity,
                  try PairedFS.identity(PairedFS.statFD(trustedResources)) == PairedFS.identity(PairedFS.statPath(trusted))
            else {
                throw PairedFailure("installed application changed while preparing backup")
            }
            print("Verified opaque paired backup: " + backup); fflush(stdout)
            phase = "replacement"
            _ = try PairedFS.check(fchdir(trustedResources), "enter verified updater directory")
            // Cover source/exec failures before updater_publish_locked installs its
            // richer rollback trap. Bash 3 can exit zero for a missing source, so
            // this early trap always fails closed until the publisher replaces it.
            // This directory is the verified pinned resource FD.
            let command = #"set -euo pipefail; umask 077; updater_result_helper=./update-helper; updater_attempt="$7"; updater_failure_reason=replacement; trap 'status=$?; [[ "$status" -ne 0 ]] || status=1; ./update-helper --write-result "$updater_attempt" "$updater_failure_reason" || true; exit "$status"' EXIT; source ./script/update_candidate.sh; source ./script/packaging_common.sh; source ./script/install_candidate.sh; updater_bind_native_preservation; updater_publish_locked "$1" "$2" "$3" "$4" "$5" "$6" "$7""#
            try execute(["/bin/bash", "-c", command, "fusion-update", work, version, build, backup,
                         held.map(String.init).joined(separator: " "), priorIdentity.map(String.init).joined(separator: ":"), attempt],
                        environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": home])
        } catch {
            throw ApplyFailure(reason: error is RestartPreferencesPending ? preferencesPendingReason : phase, underlying: error)
        }
    }

    private static func verifyInstalledDeveloperID(_ installed: String) throws {
        let requirement = #"identifier "com.obsidian-raven.fusion.mac.app" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "TEAMIDTODO""#
        _ = try command(["/usr/bin/codesign", "--verify", "--deep", "--strict", "-R", "=" + requirement, installed])
    }

    static func run(_ args: [String]) throws -> Int32 {
        umask(0o077)
        if args.count == 2 && args[0] == "--mount-active" {
            do {
                let data = try command(["/usr/bin/hdiutil", "info", "-plist"])
                guard let volumes = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any], let images = volumes["images"] as? [[String: Any]] else { return 2 }
                var mounted = false
                for image in images {
                    guard let raw = image["system-entities"] else { continue }
                    guard let entities = raw as? [[String: Any]] else { return 2 }
                    for entity in entities {
                        if let point = entity["mount-point"] {
                            guard let point = point as? String else { return 2 }
                            if point == args[1] { mounted = true }
                        }
                    }
                }
                return mounted ? 0 : 1
            } catch { return 2 }
        }
        do {
            if args.count == 1 && args[0] == "--check-install-permission" { return try installPermission("/Applications/Fusion.app") }
            else if args.count == 3 && args[0] == "--compare-resources" { try compare(args[1], args[2]) }
            else if args.count == 2 && args[0] == "--trash-work" { try trash(args[1], realHome()) }
            else if args.count == 4 && args[0] == "--complete-work" {
                try verifyInstalledDeveloperID("/Applications/Fusion.app")
                try completeWork(args[1], args[2], args[3], home: realHome(), installed: "/Applications/Fusion.app", temporary: temporaryRoot())
            }
            else if args.count == 1 && args[0] == "--clean-completed" {
                try cleanCompleted(home: realHome(), installed: "/Applications/Fusion.app", temporary: temporaryRoot(),
                                   verifyInstalled: { try verifyInstalledDeveloperID("/Applications/Fusion.app") })
            }
            else if args.count == 3 && args[0] == "--write-result" { try writeResult(realHome(), args[1], args[2]) }
            else if args.count == 5 && args[0] == "--apply" { try apply(args[1], args[2], args[3], args[4]) }
            else {
                #if FUSION_UPDATER_FIXTURES
                if try fixtureRun(args) { return 0 }
                #endif
                throw PairedFailure("invalid paired updater invocation")
            }
            return 0
        } catch {
            fputs("Automatic update stopped: \(error). Retained backup requires inspection.\n", stderr)
            if args.count == 5 && args[0] == "--apply" && validAttempt(args[4]) {
                // Persist before the old app can reopen and consume the result.
                let reason = (error as? ApplyFailure)?.reason ?? "unknown"
                do { try writeResult(realHome(), args[4], reason) }
                catch { fputs("Could not persist updater result.\n", stderr) }
                if reason == preferencesPendingReason {
                    do { try writePreferencesRetry(realHome(), args[4]) }
                    catch { fputs("Could not persist update retry notice.\n", stderr) }
                }
                do {
                    try stopped("/Applications/Fusion.app")
                    try verifyInstalledDeveloperID("/Applications/Fusion.app")
                    _ = try command(["/usr/bin/open", "/Applications/Fusion.app"])
                    try trash(args[1], realHome())
                } catch { fputs("Open Fusion manually; updater staging was retained.\n", stderr) }
            }
            return 1
        }
    }

    #if FUSION_UPDATER_FIXTURES
    // These entry points are absent from the shipped binary. No environment override
    // can redirect production preservation or publication roots.
    private static func fixtureRoot(_ root: String) throws {
        guard PairedFS.parent(root) == "/private/tmp", PairedFS.matches(PairedFS.leaf(root), "m113-fixture-[A-Za-z0-9_-]+") else { throw PairedFailure("unowned signed fixture root") }
        let fd = try PairedFS.descriptor(root); defer { close(fd) }
        try PairedFS.owned(PairedFS.statFD(fd), directory: true, privateMode: true)
        try PairedFS.owned(PairedFS.statAt(fd, "OWNED-M113-FIXTURE"))
        for child in ["home", "Applications", "Updater"] {
            let childFD = try PairedFS.descriptor(root + "/" + child); defer { close(childFD) }
            try PairedFS.owned(PairedFS.statFD(childFD), directory: true)
        }
    }
    private static func fixtureRun(_ args: [String]) throws -> Bool {
        if args.count == 2 && args[0] == "--fixture-check-install-permission" {
            try fixtureRoot(args[1])
            exit(try installPermission(args[1] + "/Applications/Fusion.app"))
        }
        if args.count == 4 && args[0] == "--fixture-write-result" {
            try fixtureRoot(args[1])
            try writeResult(args[1] + "/home", args[2], args[3]); return true
        }
        if args.count == 3 && args[0] == "--fixture-backup" {
            let root = args[1], build = args[2]
            try fixtureRoot(root); try releaseIdentity("0.0.0", build)
            let home = root + "/home", installed = root + "/Applications/Fusion.app"
            try PairedFS.owned(PairedFS.statPath(installed), directory: true)
            let scope = try scope(home), held = try locks(scope.locks)
            defer { held.forEach { close($0) } }
            print(try backup(home, installed, build, scope, held.count)); return true
        }
        if args.count == 4 && args[0] == "--fixture-inventory" {
            try fixtureRoot(args[1]); try fixturePath(args[2], root: args[1])
            guard args[3] == "private" || args[3] == "bundle" else { throw PairedFailure("invalid fixture inventory mode") }
            print(try inventory(args[2], bundle: args[3] == "bundle").count); return true
        }
        if args.count == 4 && args[0] == "--fixture-copy" {
            try fixtureRoot(args[1]); try fixturePath(args[2], root: args[1]); try fixturePath(args[3], root: args[1])
            print(try copyPrivate(args[2], args[3])); return true
        }
        if args.count == 2 && ["--fixture-locks", "--fixture-locks-inherited"].contains(args[0]) {
            let root = args[1]; try fixtureRoot(root)
            let held = try locks(scope(root + "/home").locks)
            defer { held.forEach { close($0) } }
            if args[0] == "--fixture-locks-inherited" {
                guard let executable = Bundle.main.executablePath, executable.hasPrefix("/") else { throw PairedFailure("fixture helper executable missing") }
                try execute([executable, "--fixture-hold-inherited", root, held.map(String.init).joined(separator: " ")], environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"])
            }
            print(held.count); fflush(stdout)
            _ = try PairedFS.read(STDIN_FILENO, maximum: 1); return true
        }
        if args.count == 3 && args[0] == "--fixture-hold-inherited" {
            let root = args[1]; try fixtureRoot(root)
            let paths = try scope(root + "/home").locks
            let fields = args[2].split(separator: " ")
            let held = fields.compactMap { Int32($0) }
            guard held.count == paths.count, held.count == fields.count, Set(held).count == held.count,
                  held.allSatisfy({ $0 >= 20 && $0 < 200 }) else { throw PairedFailure("invalid inherited fixture locks") }
            defer { held.forEach { close($0) } }
            for (fd, path) in zip(held, paths) {
                let info = try PairedFS.statFD(fd)
                try PairedFS.owned(info, privateMode: true)
                guard try PairedFS.stamp(info) == PairedFS.stamp(PairedFS.statPath(path)) else { throw PairedFailure("inherited fixture lock differs") }
            }
            print(held.count); fflush(stdout)
            _ = try PairedFS.read(STDIN_FILENO, maximum: 1); return true
        }
        if args.count == 3 && args[0] == "--fixture-trash-work" {
            try fixtureRoot(args[1]); try trash(args[2], args[1] + "/home", temporary: args[1]); return true
        }
        if args.count == 5 && args[0] == "--fixture-complete-work" {
            try fixtureRoot(args[1])
            try completeWork(args[2], args[3], args[4], home: args[1] + "/home", installed: args[1] + "/Applications/Fusion.app", temporary: args[1])
            return true
        }
        if args.count == 3 && args[0] == "--fixture-clean-completed" {
            try fixtureRoot(args[1])
            if args[2] == "insert-before-remove" {
                fixtureBeforeCompletedRemoval = { work in
                    try Data("late unowned fixture".utf8).write(to: URL(fileURLWithPath: work + "/Updater/late"))
                }
            }
            try cleanCompleted(home: args[1] + "/home", installed: args[1] + "/Applications/Fusion.app", temporary: args[1], afterWork: {
                if args[2] == "after-work" { _exit(86) }
            })
            return true
        }
        guard args.count == 6 && args[0] == "--fixture-apply" else { return false }
        let root = args[1], work = args[2], version = args[3], build = args[4], attempt = args[5]
        guard validAttempt(attempt) else { throw PairedFailure("invalid updater fixture attempt identity") }
        try fixtureRoot(root); try releaseIdentity(version, build)
        guard PairedFS.parent(work) == root, PairedFS.matches(PairedFS.leaf(work), workPattern) else { throw PairedFailure("unowned signed fixture work") }
        let directory = try PairedFS.descriptor(work); defer { close(directory) }
        try PairedFS.owned(PairedFS.statFD(directory), directory: true, privateMode: true)
        try compare(root + "/Updater", work + "/Updater")
        let home = root + "/home", installed = root + "/Applications/Fusion.app"
        try PairedFS.owned(PairedFS.statPath(installed), directory: true)
        try stopped(installed)
        let scope = try scope(home), held = try locks(scope.locks)
        defer { held.forEach { close($0) } }
        try stopped(installed)
        let backup = try backup(home, installed, build, scope, held.count)
        try stopped(installed)
        try execute(["/bin/bash", root + "/Updater/script/update_candidate.sh", "--locked",
                     work, version, build, backup, held.map(String.init).joined(separator: " "), attempt],
                    environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": home])
    }
    private static func fixturePath(_ path: String, root: String) throws {
        guard path.hasPrefix(root + "/"), !path.split(separator: "/").contains("..") else { throw PairedFailure("unowned signed fixture path") }
    }
    #endif
}
